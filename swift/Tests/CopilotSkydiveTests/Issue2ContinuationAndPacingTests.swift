import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor Issue2MockTransport: RealtimeTransport {
    struct SentUserText: Sendable {
        let text: String
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConnected = true
    private(set) var sentTexts: [SentUserText] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        sentTexts.append(
            SentUserText(text: text, attachedImages: images, triggerResponse: triggerResponse)
        )
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTexts.append(
            SentUserText(
                text: text,
                attachedImages: attachedImages,
                triggerResponse: triggerResponse
            )
        )
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

private actor Issue2RequestRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
    }

    func count() -> Int {
        requests.count
    }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { req in
            let body = try XCTUnwrap(req.httpBody)
            let obj = try JSONSerialization.jsonObject(with: body, options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }
}

private final class Issue2LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        transform(&storage)
    }
}

final class Issue2ContinuationAndPacingTests: XCTestCase {

    private func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.8) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(
            dest,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeTestFrame(width: Int = 640, height: Int = 400) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let pixels = [UInt8](repeating: 255, count: width * height * 4)
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let jpeg = try encodeJPEG(cgImage)
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: Double(width * 2),
            screenHeight: Double(height * 2),
            imageWidth: width,
            imageHeight: height
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: [120],
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func waitUntil(
        timeoutSeconds: Double = 3.0,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func makePCM16Chunk(durationMs: Int, amplitude: Double, sampleRate: Int = 24_000) -> Data {
        let sampleCount = max(1, sampleRate * durationMs / 1000)
        var bytes = Data(capacity: sampleCount * 2)
        for idx in 0..<sampleCount {
            let phase = Double(idx) / Double(sampleRate) * 2.0 * .pi * 440.0
            let value = sin(phase) * amplitude
            let clamped = max(-1.0, min(1.0, value))
            var sample = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &sample) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    // MARK: - 1. Issue 1 Copilot Review Polish: Energy Fallback Defaults & Short-Burst Telemetry

    func testClientEnergyVADFallbackDefaultsAndStopThresholdClamping() {
        let defaults = ClientEnergyVAD.Configuration()
        XCTAssertEqual(defaults.minSpeechMs, 120)
        XCTAssertEqual(defaults.speechStopThreshold ?? -1, 0.010, accuracy: 1e-6)
        XCTAssertEqual(defaults.effectiveStopRMS, 0.010, accuracy: 1e-6)

        // When a caller provides a start threshold lower than the default stop threshold,
        // effectiveStopRMS must clamp down to effectiveStartRMS so speech can still end.
        let lowStart = ClientEnergyVAD.Configuration(speechStartThreshold: 0.004)
        XCTAssertEqual(lowStart.effectiveStartRMS, 0.004, accuracy: 1e-6)
        XCTAssertEqual(lowStart.effectiveStopRMS, 0.004, accuracy: 1e-6)

        // Short burst (< 120ms) triggers shouldClearBuffer with diagnostic timing fields populated.
        let vadCfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.02,
            speechStopThreshold: 0.01,
            silenceDurationMs: 100,
            minSpeechMs: 120,
            preRollChunks: 1,
            minOnsetFrames: 1
        )
        let vad = ClientEnergyVAD(configuration: vadCfg)
        let speech60ms = makePCM16Chunk(durationMs: 60, amplitude: 0.15)
        let silence120ms = makePCM16Chunk(durationMs: 120, amplitude: 0.0)

        let start = vad.process(speech60ms)
        XCTAssertTrue(start.didStartSpeech)

        let end = vad.process(silence120ms)
        XCTAssertTrue(end.didEndSpeech)
        XCTAssertTrue(end.shouldClearBuffer)
        XCTAssertFalse(end.shouldCommit)
        XCTAssertEqual(end.minSpeechThresholdMs, 120)
        XCTAssertEqual(end.discardedSpeechMs ?? -1, 60.0, accuracy: 5.0)
    }

    func testAzureTranscriptionClientLogsShortBurstDiscardedTelemetry() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-short-burst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com",
            "SKYDIVE_SILERO_VAD": "0",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
        ])
        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
        let vadCfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.02,
            speechStopThreshold: 0.01,
            silenceDurationMs: 100,
            minSpeechMs: 120,
            preRollChunks: 1,
            minOnsetFrames: 1
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { _ in },
            telemetry: telemetry
        )
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        // Feed 60ms of loud speech (< 120ms default minSpeechMs), then 150ms silence.
        await client.appendAudioPCM16(makePCM16Chunk(durationMs: 60, amplitude: 0.25))
        await client.appendAudioPCM16(makePCM16Chunk(durationMs: 150, amplitude: 0.0))

        // Wait for async telemetry write and inspect session JSONL file.
        let foundTelemetry = await waitUntil(timeoutSeconds: 2.0) {
            guard let url = telemetry.fileURL,
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                return false
            }
            return text.contains("vad.short_burst_discarded")
        }
        XCTAssertTrue(
            foundTelemetry,
            "Expected vad.short_burst_discarded telemetry event when short burst clears buffer"
        )
    }

    // MARK: - 2. EnvConfig Knobs

    func testEnvConfigIssue2DefaultsAndOverrides() {
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.maxContinuationTurns, 150)
        XCTAssertEqual(defaults.maxCommandsPerBatch, 100)
        XCTAssertEqual(defaults.maxBatchScreenshots, 1)

        let unlimited = EnvConfig(values: [
            "SKYDIVE_MAX_CONTINUATION_TURNS": "0",
            "SKYDIVE_MAX_COMMANDS_PER_BATCH": "120",
            "SKYDIVE_MAX_BATCH_SCREENSHOTS": "4",
        ])
        XCTAssertEqual(unlimited.maxContinuationTurns, 0)
        XCTAssertEqual(unlimited.maxCommandsPerBatch, 120)
        XCTAssertEqual(unlimited.maxBatchScreenshots, 4)

        // Invalid/negative values safely fall back to defaults, while batch screenshots clamps to [1, 5].
        let invalidAndClamped = EnvConfig(values: [
            "SKYDIVE_MAX_CONTINUATION_TURNS": "-5",
            "SKYDIVE_MAX_COMMANDS_PER_BATCH": "0",
            "SKYDIVE_MAX_BATCH_SCREENSHOTS": "99",
        ])
        XCTAssertEqual(invalidAndClamped.maxContinuationTurns, 150)
        XCTAssertEqual(invalidAndClamped.maxCommandsPerBatch, 100)
        XCTAssertEqual(invalidAndClamped.maxBatchScreenshots, 5)
    }

    // MARK: - 3. ResponsesConversationWindow High-Watermark Text Item Pruning & Server Chain Resync

    func testResponsesConversationWindowItemWatermarkPruningAndServerChainReset() async throws {
        var window = ResponsesConversationWindow(
            instructions: "STATIC_PROMPT",
            sessionID: "item-wm-test"
        )

        // 159 text items remain strictly append-only (Prompt Cache warm, zero pruning).
        for i in 1...159 {
            window.appendUserMessage(text: "Step \(i)", images: [], imageDetail: .auto)
        }
        XCTAssertEqual(window.serializedInput().count, 159)
        XCTAssertEqual(window.prunedItemCount, 0)

        // 160th item triggers batch prune: keeps [head (1), summaryMarker (1)] + latest 80 = 82 items.
        window.appendUserMessage(text: "Step 160", images: [], imageDetail: .auto)
        XCTAssertEqual(window.serializedInput().count, 82)
        XCTAssertEqual(window.prunedItemCount, 79)

        let serialized = window.serializedInput()
        XCTAssertEqual(serialized.count, 82)
        let firstText = ((serialized[0]["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertEqual(firstText, "Step 1", "Original task head message must be preserved")
        let markerText = ((serialized[1]["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(markerText.contains("earlier 79 conversation items archived"), "Summary marker must report pruned count")
        let lastText = ((serialized.last?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertEqual(lastText, "Step 160")

        // Next 77 items (82 -> 159) must NOT prune again (cache remains warm between watermarks).
        for i in 161...237 {
            window.appendUserMessage(text: "Step \(i)", images: [], imageDetail: .auto)
        }
        XCTAssertEqual(window.serializedInput().count, 159)
        XCTAssertEqual(window.prunedItemCount, 79)

        // Server-chain sync in ResponsesClient: verify previous_response_id resets when item pruning fires.
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
        ])
        let recorder = Issue2RequestRecorder()
        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_PROMPT",
            sessionID: "item-wm-chain",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let idx = await recorder.count()
                let sse = """
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_\(idx)"}}

                event: response.output_text.delta
                data: {"type":"response.output_text.delta","delta":"ok \(idx)"}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_\(idx)"}}

                """
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        await client.setEventHandler { _ in }
        try await client.connect()

        // First request establishes server chain (`resp_1`), adding 2 items (user + assistant).
        try await client.sendUserText("Initial prompt", attachedImages: [], triggerResponse: true)
        // Second request uses `previous_response_id == "resp_1"`.
        try await client.sendUserText("Second prompt", attachedImages: [], triggerResponse: true)

        // Append 156 text-only items without triggering responses so we sit at 160 items -> triggers item prune!
        for i in 1...156 {
            try await client.sendUserText("Background \(i)", attachedImages: [], triggerResponse: false)
        }
        // Next triggered request must reset `previous_response_id` (nil) and resend the pruned full input array.
        try await client.sendUserText("After prune", attachedImages: [], triggerResponse: true)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertNil(bodies[0]["previous_response_id"])
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_1")
        XCTAssertNil(
            bodies[2]["previous_response_id"],
            "Item watermark pruning must reset previous_response_id to resync server chain"
        )
        let resyncedInput = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
        XCTAssertEqual(resyncedInput.count, 83, "Expected [head, marker] + 80 tail + newly appended prompt")
    }

    // MARK: - 4. Decoupled Lightweight Inter-Command Transition Pacing

    func testInterCommandSettleNsRules() {
        let moveCmd = SkydiveAppEvent.Command(kind: .move, point: SkydiveAppEvent.Point(x: 100, y: 100))
        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
        let holdCmd = SkydiveAppEvent.Command(kind: .hold, button: .left, keyToken: "left")
        let releaseCmd = SkydiveAppEvent.Command(kind: .release)
        let hotkeyCmd = SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "spotlight")
        let pressCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "up")
        let textCmd = SkydiveAppEvent.Command(kind: .text, text: "Safari")
        let sleepCmd = SkydiveAppEvent.Command(kind: .sleep, durationMs: 250)
        let hardSleepCmd = SkydiveAppEvent.Command(kind: .sleep, durationMs: 1000, hardSleep: true)

        // UI focus triggers (`click`, `hotkey`) -> subsequent action get 80ms transition settle.
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: clickCmd, next: textCmd), DesktopSession.uiTriggerTransitionSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: hotkeyCmd, next: textCmd), DesktopSession.uiTriggerTransitionSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: clickCmd, next: pressCmd), DesktopSession.uiTriggerTransitionSettleNs)

        // Consecutive rapid unmodified `press` commands are deduplicated to 0ms here because
        // `DesktopInput.executePress` already enforces the single clean ~25ms/key cadence.
        // Modified chords, special boundary keys (`return`/`tab`/`escape`), and `press <-> text`
        // preserve the full 30ms keyboard pacing.
        let modifiedPressCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+c")
        let returnPressCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "return")
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: pressCmd, next: pressCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: modifiedPressCmd, next: pressCmd), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: returnPressCmd, next: pressCmd), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: pressCmd, next: textCmd), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: textCmd, next: pressCmd), DesktopSession.keyboardPacingSettleNs)

        // Pointer chaining (`move -> click`, `move -> hold`, `hold -> move`, `move -> release`) stays 0ms.
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: moveCmd, next: clickCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: moveCmd, next: holdCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: holdCmd, next: moveCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: moveCmd, next: releaseCmd), 0)

        // Explicit `sleep` / `sleep ... hard` already pace themselves -> 0ms before or after.
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: clickCmd, next: sleepCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: hotkeyCmd, next: hardSleepCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: sleepCmd, next: textCmd), 0)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: hardSleepCmd, next: pressCmd), 0)
    }

    // MARK: - 5. Continuation Turn Counting, User-Facing Pause Notice & Unlimited (0) Mode

    @MainActor
    func testContinuationLimitCountsModelTurnsNotAtomicCommandsAndEmitsPauseNotice() async throws {
        let frame = try makeTestFrame()
        let transport = Issue2MockTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let pressedKeys = Issue2LockedBox<[String]>([])
        let completedReply = Issue2LockedBox<String?>(nil)

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { token, _ in
                pressedKeys.mutate { $0.append(token) }
                return true
            },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            maxContinuationTurns: 2
        )
        session.onTurnCompleted = { reply, _ in completedReply.value = reply }

        session.submitTextPrompt("Play 2048")
        let sent1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent1)

        // Model turn 1 emits 5 atomic `press` commands -> counts as 1 model turn (not 5!).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press up\npress left\npress down\npress right\npress up\n"))
        session.dispatchEventForTesting(.responseDone)

        let sent2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(sent2, "Turn 1 with 5 atomic commands must still continue because completedModelTurns (1) < maxContinuationTurns (2)")
        XCTAssertEqual(pressedKeys.value.count, 5)

        // Model turn 2 emits 5 more atomic `press` commands -> hits maxContinuationTurns (2) and pauses with clear notice!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press left\npress down\npress right\npress up\npress left\n"))
        session.dispatchEventForTesting(.responseDone)

        let finished = await waitUntil { completedReply.value != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(pressedKeys.value.count, 10, "All 10 atomic commands across 2 turns must have executed")
        let sentTotal = await transport.sentTexts.count
        XCTAssertEqual(sentTotal, 2, "Must not send turn 3 once maxContinuationTurns == 2 is reached")
        XCTAssertTrue(
            (completedReply.value ?? "").contains("已连续执行 2 轮并暂停"),
            "Pause notice must be surfaced to the user when continuation limit is hit"
        )
        XCTAssertEqual(state.statusText, "已连续执行 2 轮并暂停")
    }

    @MainActor
    func testMaxContinuationTurnsZeroMeansUnlimited() async throws {
        let frame = try makeTestFrame()
        let transport = Issue2MockTransport()
        let cfg = EnvConfig(values: [:])
        let completed = Issue2LockedBox<Bool>(false)

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { _, _ in true },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            maxContinuationTurns: 0
        )
        session.onTurnCompleted = { _, _ in completed.value = true }

        session.submitTextPrompt("Keep going until done")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)

        // Run 4 consecutive continuation turns — unlimited mode must never auto-pause.
        for expectedSent in 2...5 {
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press up\n"))
            session.dispatchEventForTesting(.responseDone)
            let reached = await waitUntil { await transport.sentTexts.count == expectedSent }
            XCTAssertTrue(reached, "Unlimited mode (0) must continue to turn \(expectedSent)")
        }
        XCTAssertFalse(completed.value)

        // Finally finish with natural prose.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("完成啦！"))
        session.dispatchEventForTesting(.responseDone)
        let done = await waitUntil { completed.value }
        XCTAssertTrue(done)
    }

    // MARK: - 6. Per-Batch Atomic Command Cap, Single Final-Frame Capture, Fail-Fast & Pointer Marker Preservation

    @MainActor
    func testPerBatchCapSingleFinalFrameAndPointerMarkerPreservedAcrossTrailingKeys() async throws {
        let frame = try makeTestFrame()
        let transport = Issue2MockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])
        let captureCount = Issue2LockedBox<Int>(0)
        let executedTools = Issue2LockedBox<[String]>([])
        let sleepDurations = Issue2LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in
                captureCount.mutate { $0 += 1 }
                return frame
            },
            audioStart: {},
            dockCheck: { _ in false },
            clickAction: { _, _, _, _ in },
            moveAction: { _ in },
            pressKeysAction: { _, _ in true },
            postActionSleep: { ns in sleepDurations.mutate { $0.append(ns) } }
        )
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            maxContinuationTurns: 5,
            maxCommandsPerBatch: 4
        )
        session.onToolExecuted = { rec in executedTools.mutate { $0.append(rec.name) } }

        session.submitTextPrompt("Click and press keys rapidly")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)
        XCTAssertEqual(captureCount.value, 1)

        // Emit 6 commands in one batch (cap = 4): move, click, press, press, [skipped: press, press]
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(
            .assistantTextDelta("move 220,140\nclick\npress up\npress down\npress left\npress right\n")
        )
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(s2)

        // Exactly 4 commands executed; remaining 2 skipped cleanly with diagnostic reported.
        XCTAssertEqual(executedTools.value, ["move", "click", "press", "press"])
        let continuation = await transport.sentTexts[1]
        XCTAssertTrue(
            continuation.text.contains("Reached per-batch command limit (4); skipped 2 remaining command(s)."),
            "Per-batch cap diagnostic must appear in Tier-2 continuation header"
        )

        // Single end-of-batch final capture only (1 initial + 1 final = 2 total, zero mid-batch captures!).
        XCTAssertEqual(captureCount.value, 2)
        XCTAssertEqual(continuation.attachedImages.count, 1)

        // Picture-pixel pointer hint must still be preserved across trailing `press` commands while keeping raw JPEG unannotated (#121).
        XCTAssertNil(session.lastOutboundAnnotatedJPEG)
        XCTAssertEqual(continuation.attachedImages[0].jpegData, frame.jpegData)
        XCTAssertTrue(
            continuation.text.contains("Last pointer: click at (220,140) in picture px"),
            "Pointer hint must survive trailing press commands; got:\n\(continuation.text)"
        )

        // Hitting the per-batch cap marks abortedBatchOnError = true, so recovery capture skips fastPostActionSettleNs.
        XCTAssertFalse(sleepDurations.value.contains(DesktopSession.fastPostActionSettleNs))
    }

    @MainActor
    func testFailFastIgnoresLateStreamedCommandsAndCapturesFailureFrameImmediately() async throws {
        let frame = try makeTestFrame()
        let transport = Issue2MockTransport()
        let cfg = EnvConfig(values: [:])
        let executedTools = Issue2LockedBox<[String]>([])
        let sleepDurations = Issue2LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { token, _ in token != "bad_key" },
            postActionSleep: { ns in sleepDurations.mutate { $0.append(ns) } }
        )
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.onToolExecuted = { rec in executedTools.mutate { $0.append(rec.name) } }

        session.submitTextPrompt("Fail fast across SSE chunks")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)

        session.dispatchEventForTesting(.responseCreated)
        // First SSE chunk has a failing command followed by another queued command.
        session.dispatchEventForTesting(.assistantTextDelta("press bad_key\npress up\n"))
        let failedLogged = await waitUntil { executedTools.value.count == 1 }
        XCTAssertTrue(failedLogged)

        // Second SSE chunk arrives AFTER the error in the SAME response -> must be ignored!
        session.dispatchEventForTesting(.assistantTextDelta("press down\n"))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(s2)

        XCTAssertEqual(executedTools.value, ["press"], "Neither queued nor late-streamed commands may run after a batch error")
        XCTAssertFalse(
            sleepDurations.value.contains(DesktopSession.fastPostActionSettleNs),
            "Fail-fast error frame must capture immediately without waiting fastPostActionSettleNs"
        )
    }
}
