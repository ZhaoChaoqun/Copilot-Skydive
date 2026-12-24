import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor Issue12MockTransport: RealtimeTransport {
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

private final class Issue12LockedBox<Value>: @unchecked Sendable {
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

final class Issue12PipelineFixesTests: XCTestCase {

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
        let pixels = [UInt8](repeating: 240, count: width * height * 4)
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

    private func readTelemetryRecords(in directory: URL) throws -> [[String: Any]] {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "jsonl" }
        var records: [[String: Any]] = []
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            for line in content.split(separator: "\n") where !line.isEmpty {
                if let data = line.data(using: .utf8),
                   let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    records.append(obj)
                }
            }
        }
        return records
    }

    // MARK: - Fix 1: Empty Final Transcript Recovery & Telemetry

    @MainActor
    func testEmptyFinalTranscriptRestoresListeningStateClearsBuffersAndLogsTelemetry() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let telemetryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue12-empty-transcript-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: telemetryDir) }

        let telemetry = TelemetryLogger(
            directory: telemetryDir,
            enabledOverride: true,
            keepTextOverride: true
        )
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            micPermission: { true },
            audioStart: {},
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )

        session.startVoiceSession()
        let voiceReady = await waitUntil { state.isVoiceActive && state.phase == .listening && state.statusText == "正在聆听…" }
        XCTAssertTrue(voiceReady)

        // Simulate speech onset (captures prewarmed frame & snapshot), speechStopped, then whitespace-only final transcript.
        session.dispatchEventForTesting(.speechStarted)
        let onsetReady = await waitUntil {
            session.speechOnsetSnapshot?.prewarmedFrame != nil && session.prewarmedFrame != nil
        }
        XCTAssertTrue(onsetReady)

        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.statusText, "转写中…")

        let whitespaceRaw = "  \n\t "
        session.dispatchEventForTesting(.userTranscript(whitespaceRaw, isFinal: true))

        let sentCount = await transport.sentTexts.count
        XCTAssertEqual(sentCount, 0, "Empty/whitespace final transcript must not submit a turn")
        XCTAssertEqual(state.phase, .listening, "Voice phase must recover to .listening")
        XCTAssertEqual(state.statusText, "正在聆听…", "Status text must not stay stuck on '转写中…'")
        XCTAssertEqual(state.liveTranscript, "", "Live transcript must be cleared")
        XCTAssertNil(session.speechOnsetSnapshot, "speechOnsetSnapshot must be cleared")
        XCTAssertNil(session.prewarmedFrame, "prewarmedFrame must be cleared")
        XCTAssertNil(session.speechOnsetTask, "speechOnsetTask must be cleared")

        let records = try readTelemetryRecords(in: telemetryDir)
        let emptyEvents = records.filter { ($0["name"] as? String) == "transcription.empty_completed" }
        XCTAssertEqual(emptyEvents.count, 1, "Must log exactly one transcription.empty_completed event")
        XCTAssertEqual(emptyEvents.first?["raw_length"] as? Int, whitespaceRaw.count)
        XCTAssertEqual(emptyEvents.first?["had_active_turn"] as? Bool, false)
    }

    @MainActor
    func testEmptyFinalTranscriptRestoresIdleMutedAndCancelsInFlightPrewarmTask() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])

        // Slow captureFrame (~60ms) to verify that cancelling speechOnsetTask prevents stale prewarmedFrame writes.
        let env = DesktopEnvironment(
            captureFrame: { _ in
                try? await Task.sleep(nanoseconds: 60_000_000)
                return frame
            },
            audioStart: {},
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        // Case 1: Voice turns off while an in-flight speechOnsetTask / transcribing state is pending.
        state.isVoiceActive = true
        state.isMuted = false
        session.dispatchEventForTesting(.speechStarted)
        state.phase = .thinking
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.statusText, "转写中…")
        state.isVoiceActive = false

        session.dispatchEventForTesting(.userTranscript("", isFinal: true))
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.statusText, "就绪 · \(cfg.voiceHotkeyDisplayLabel) 唤醒")
        XCTAssertNil(session.speechOnsetSnapshot)
        XCTAssertNil(session.prewarmedFrame)
        XCTAssertNil(session.speechOnsetTask)

        // Wait past the slow capture duration and verify the cancelled onset task did NOT repopulate prewarmedFrame.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(session.prewarmedFrame, "Cancelled speechOnsetTask must not repopulate prewarmedFrame")
        XCTAssertNil(session.speechOnsetSnapshot)

        // Case 2: Voice active + muted must restore .muted and "已静音".
        state.isVoiceActive = true
        state.isMuted = true
        state.phase = .thinking
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("", isFinal: true))
        XCTAssertEqual(state.phase, .muted)
        XCTAssertEqual(state.statusText, "已静音")
    }

    @MainActor
    func testEmptyFinalTranscriptDuringActiveTurnPreservesActivePhaseAndLogsHadActiveTurn() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let telemetryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue12-active-turn-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: telemetryDir) }

        let telemetry = TelemetryLogger(
            directory: telemetryDir,
            enabledOverride: true,
            keepTextOverride: true
        )
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("Describe the screen")
        let sent = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(state.phase, .thinking)

        // Empty transcript arrives while a turn is already active -> must NOT reset phase to .idle.
        session.dispatchEventForTesting(.userTranscript("", isFinal: true))
        XCTAssertEqual(state.phase, .thinking, "Active turn phase must not be reset by stray empty transcript")
        XCTAssertNil(session.speechOnsetSnapshot)
        XCTAssertNil(session.prewarmedFrame)

        let records = try readTelemetryRecords(in: telemetryDir)
        let emptyEvents = records.filter { ($0["name"] as? String) == "transcription.empty_completed" }
        XCTAssertEqual(emptyEvents.count, 1)
        XCTAssertEqual(emptyEvents.first?["raw_length"] as? Int, 0)
        XCTAssertEqual(emptyEvents.first?["had_active_turn"] as? Bool, true)
    }

    // MARK: - Fix 2: Per-Batch Command Cap Fail-Fast Abort & Recovery Settle Skip

    @MainActor
    func testPerBatchCapSetsAbortedBatchBlocksLateStreamedCommandsAndSkipsPostActionSettle() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let cfg = EnvConfig(values: [:])
        let executedTools = Issue12LockedBox<[String]>([])
        let sleepDurations = Issue12LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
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
            maxCommandsPerBatch: 2
        )
        session.onToolExecuted = { rec in executedTools.mutate { $0.append(rec.name) } }

        session.submitTextPrompt("Run batch exceeding command cap across SSE chunks")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)

        session.dispatchEventForTesting(.responseCreated)
        // Chunk 1 exceeds maxCommandsPerBatch (2): executes 2, drops 1, and must set abortedBatchOnError = true.
        session.dispatchEventForTesting(.assistantTextDelta("press up\npress down\npress left\n"))
        let chunk1Drained = await waitUntil {
            executedTools.value.count == 2 && !session.isCommandRunnerActive
        }
        XCTAssertTrue(chunk1Drained)

        // Chunk 2 & 3 arrive later on the SAME SSE stream before responseDone -> must fail fast with zero duplicate diagnostics.
        session.dispatchEventForTesting(.assistantTextDelta("press right\npress up\n"))
        session.dispatchEventForTesting(.assistantTextDelta("press down\n"))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(s2)

        XCTAssertEqual(executedTools.value, ["press", "press"])
        let continuation = await transport.sentTexts[1]
        let capMarker = "Reached per-batch command limit (2);"
        let occurrences = continuation.text.components(separatedBy: capMarker).count - 1
        XCTAssertEqual(
            occurrences,
            1,
            "Late streamed commands after hitting per-batch cap must not emit duplicate cap diagnostics. Header:\n\(continuation.text)"
        )
        XCTAssertFalse(
            sleepDurations.value.contains(DesktopSession.fastPostActionSettleNs),
            "Recovery screenshot after hitting per-batch cap must skip fastPostActionSettleNs"
        )
    }

    @MainActor
    func testNormalBatchWithinCapStillRunsFastPostActionSettle() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let cfg = EnvConfig(values: [:])
        let sleepDurations = Issue12LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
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

        session.submitTextPrompt("Run two keys within batch cap")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press up\npress down\n"))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(s2)
        XCTAssertTrue(
            sleepDurations.value.contains(DesktopSession.fastPostActionSettleNs),
            "Non-aborted batch must still wait fastPostActionSettleNs before final continuation screenshot"
        )
    }

    // MARK: - Fix 3: Epoch-Aware Sleep Cancellation & Zero Cross-Turn Leakage

    @MainActor
    func testInterruptAbortsInFlightLongAdaptiveSleepImmediately() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let cfg = EnvConfig(values: [:])

        // Explicitly omit `postActionSleep` so `DesktopSession` wires real `performAdaptiveSleep`.
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {}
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

        let sleepCommand = SkydiveAppEvent.Command(kind: .sleep, durationMs: 2000)
        // Run in an unstructured task that is NOT cancelled directly — only `session.interrupt()` bumps `turnEpoch`.
        let sleepTask = Task {
            try await session.executeCommandForTesting(sleepCommand)
        }

        try? await Task.sleep(nanoseconds: 35_000_000)
        let interruptAt = CFAbsoluteTimeGetCurrent()
        session.interrupt()

        _ = try await sleepTask.value
        let wakeLatencyMs = (CFAbsoluteTimeGetCurrent() - interruptAt) * 1000.0
        XCTAssertLessThan(
            wakeLatencyMs,
            150.0,
            "Bumping turnEpoch via interrupt() must wake in-flight long sleep (2000ms) in < 150ms, took \(wakeLatencyMs)ms"
        )
    }

    @MainActor
    func testInterruptAbortsInFlightShortMicroSleepImmediately() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let cfg = EnvConfig(values: [:])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {}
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

        // 400ms is below EarlyExitWaitDetector.activationThresholdMs (500ms) and tests the micro-wait path.
        let sleepCommand = SkydiveAppEvent.Command(kind: .sleep, durationMs: 400)
        let sleepTask = Task {
            try await session.executeCommandForTesting(sleepCommand)
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        let interruptAt = CFAbsoluteTimeGetCurrent()
        session.interrupt()

        _ = try await sleepTask.value
        let wakeLatencyMs = (CFAbsoluteTimeGetCurrent() - interruptAt) * 1000.0
        XCTAssertLessThan(
            wakeLatencyMs,
            150.0,
            "Bumping turnEpoch via interrupt() must wake in-flight micro-sleep (400ms) in < 150ms, took \(wakeLatencyMs)ms"
        )
    }

    @MainActor
    func testNewTurnMidLongSleepAbortsStaleSleepWithZeroCrossTurnLeakage() async throws {
        let frame = try makeTestFrame()
        let transport = Issue12MockTransport()
        let cfg = EnvConfig(values: [:])
        let pressedKeys = Issue12LockedBox<[String]>([])
        let executedTools = Issue12LockedBox<[String]>([])
        let turn2Completed = Issue12LockedBox<Bool>(false)

        // Omit `postActionSleep` so real epoch-aware `performAdaptiveSleep` executes.
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { token, _ in
                pressedKeys.mutate { $0.append(token) }
                return true
            }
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
        session.onTurnCompleted = { _, err in
            if err == nil {
                turn2Completed.value = true
            }
        }

        // Turn 1: begins a long `sleep 2000` followed by `press up` and `responseDone`.
        session.submitTextPrompt("Turn 1 long sleep")
        let s1 = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(s1)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 2000\npress up\n"))
        session.dispatchEventForTesting(.responseDone)

        let runnerActive = await waitUntil { session.isCommandRunnerActive }
        XCTAssertTrue(runnerActive)
        try? await Task.sleep(nanoseconds: 35_000_000)

        // Submit Turn 2 mid-sleep: must abort Turn 1's sleep immediately without leaking `sleep` or `press up`.
        let switchAt = CFAbsoluteTimeGetCurrent()
        session.submitTextPrompt("Turn 2 immediate action")
        let s2 = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(s2)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press down\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let finished = await waitUntil(timeoutSeconds: 2.0) { turn2Completed.value }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - switchAt) * 1000.0
        XCTAssertTrue(finished, "Turn 2 must complete cleanly after interrupting Turn 1's sleep")
        XCTAssertLessThan(
            elapsedMs,
            500.0,
            "Turn 2 must not be delayed by Turn 1's 2000ms sleep; elapsed=\(elapsedMs)ms"
        )
        XCTAssertEqual(pressedKeys.value, ["down"], "Stale Turn 1 'press up' must never execute")
        XCTAssertEqual(
            executedTools.value,
            ["press", "stop"],
            "Interrupted Turn 1 sleep must not emit a late ToolExecutionRecord into Turn 2"
        )
        let totalSent = await transport.sentTexts.count
        XCTAssertEqual(totalSent, 2, "Stale Turn 1 response finalizer must not emit a continuation turn")
    }
}
