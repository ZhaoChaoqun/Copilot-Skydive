import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Helpers

private final class Issue106Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    init(start: TimeInterval = 1_000.0) {
        self.value = start
    }

    var now: TimeInterval {
        lock.withLock { value }
    }

    func advance(ms: Double) {
        lock.withLock { value += ms / 1000.0 }
    }
}

private final class Issue106EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(event: AzureTranscriptionEvent, utteranceID: String?)] = []

    func append(_ event: AzureTranscriptionEvent, utteranceID: String?) {
        lock.withLock {
            stored.append((event, utteranceID))
        }
    }

    var completedItems: [(itemID: String, transcript: String, metrics: SpeechUtteranceMetrics?, utteranceID: String?)] {
        lock.withLock {
            stored.compactMap { entry in
                if case .completed(let itemID, let transcript, let metrics) = entry.event {
                    return (itemID, transcript, metrics, entry.utteranceID)
                }
                return nil
            }
        }
    }
}

private actor Issue106SpeculativeMockTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent, UInt64?, String?) -> Void)?
    private(set) var sentTexts: [String] = []
    private(set) var startedSpeculativeIDs: [UUID] = []
    private(set) var discardedSpeculativeIDs: [UUID] = []
    private var responseGen: UInt64 = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = { event, _, _ in handler(event) }
    }

    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        self.handler = { event, gen, _ in handler(event, gen) }
    }

    func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async {
        self.handler = handler
    }

    nonisolated func reserveResponseGeneration() -> UInt64? { nil }
    nonisolated var supportsSpeculativeResponses: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        true
    }

    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        if attempt?.tryMarkDispatched() == false { return nil }
        let id = UUID()
        startedSpeculativeIDs.append(id)
        return id
    }

    func discardSpeculativeResponse(id: UUID) async {
        discardedSpeculativeIDs.append(id)
    }

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        try await sendUserText(text, attachedImages: [], triggerResponse: triggerResponse, responseGeneration: nil)
    }

    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
        try await sendUserText(text, attachedImages: attachedImages, triggerResponse: triggerResponse, responseGeneration: nil)
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws {
        sentTexts.append(text)
        if triggerResponse {
            responseGen &+= 1
            let gen = responseGeneration ?? responseGen
            handler?(.responseCreated, gen, nil)
            handler?(.assistantTextDelta("stop\n"), gen, nil)
            handler?(.responseDone, gen, nil)
        }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
    func resetConversation(rotateCacheKey: Bool) async {}
}

// MARK: - Issue #106 Tests

final class Issue106PerUtteranceASRDeadlineTests: XCTestCase {

    private func makeSinePCM16(durationMs: Int = 40, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 300.0 * Double(i) / Double(sampleRate)
            let value = peakAmplitude * sin(phase)
            let sample = Int16(clamping: Int((value * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeSolidFrame() throws -> CapturedFrame {
        let imageWidth = 1280
        let imageHeight = 720
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: imageWidth,
                height: imageHeight,
                bitsPerComponent: 8,
                bytesPerRow: imageWidth * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: 401,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 51, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        pollIntervalNs: UInt64 = 10_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return await condition()
    }

    // MARK: - 1. End-to-End: Single Authority Timeout, Utterance #2 Never Cancels #1, Late #1 Dropped, Younger #2 Survives

    @MainActor
    func testUtterance1DeadlineFiresDespiteUtterance2SpeechStartedAndDropsLateUtterance1FinalEndToEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue106-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_TELEMETRY_KEEP_TEXT": "1",
        ])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.03,
            speechStopThreshold: 0.015,
            silenceDurationMs: 80,
            minSpeechMs: 80,
            preRollChunks: 0,
            minOnsetFrames: 1,
            minUtterancePeakRMS: 0.015
        )
        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 0.14,
                stallRecoveryTimeoutThreshold: 2
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )

        final class CapturedRequests: @unchecked Sendable {
            private let lock = NSLock()
            private var bodies: [String] = []
            func append(_ body: String) { lock.withLock { bodies.append(body) } }
            var snapshot: [String] { lock.withLock { bodies } }
        }
        let capturedRequests = CapturedRequests()

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue106-e2e",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                if let body = req.httpBody, let text = String(data: body, encoding: .utf8) {
                    capturedRequests.append(text)
                }
                let sse =
                    "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_u2\"}}\n\n" +
                    "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
                    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_u2\",\"status\":\"completed\"}}\n\n" +
                    "data: [DONE]\n\n"
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )
        let frame = try makeSolidFrame()
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        try await transport.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s106"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s106","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        state.isVoiceActive = true
        state.phase = .listening

        let speech40 = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // 1. Utterance #1 commits via local VAD and receives server `committed` echo (`item_u1`).
        for _ in 0..<3 { await sttClient.appendAudioPCM16(speech40) }
        for _ in 0..<2 { await sttClient.appendAudioPCM16(floor40) }
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u1"}"#)

        let pendingAfterU1 = await sttClient.pendingASRCommits()
        XCTAssertEqual(pendingAfterU1.count, 1)
        XCTAssertEqual(pendingAfterU1[0].telemetryUtteranceID, "u001")
        XCTAssertEqual(pendingAfterU1[0].itemID, "item_u1")
        XCTAssertEqual(pendingAfterU1[0].connectionGeneration, 1)

        // 2. Utterance #2 starts speaking +50ms later AND commits -> MUST NOT cancel #1's deadline!
        try await Task.sleep(nanoseconds: 50_000_000)
        for _ in 0..<3 { await sttClient.appendAudioPCM16(speech40) }
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_u2","intermediate":"打开计算器"}"#)
        for _ in 0..<2 { await sttClient.appendAudioPCM16(floor40) }
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u2"}"#)

        let pendingBoth = await sttClient.pendingASRCommits()
        XCTAssertEqual(pendingBoth.count, 2, "Both #1 and younger #2 must track independent deadlines")

        // 3. Wait for #1's 140ms deadline to fire while younger #2 still has ~70ms remaining!
        let u1TimedOut = await waitUntil(timeoutSeconds: 1.0) {
            let timedOutCount = await sttClient.timedOutASRCommitCount()
            let pending = await sttClient.pendingASRCommits()
            return timedOutCount == 1 && pending.count == 1 && pending[0].itemID == "item_u2"
        }
        XCTAssertTrue(u1TimedOut, "Utterance #1 deadline must fire without wiping younger Utterance #2")

        // 4. Late zombie Final for timed-out Utterance #1 arrives -> dropped cleanly (zero submitPrompt!).
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u1","transcript":"删除所有文件"}"#)

        // 5. Younger Utterance #2 completes within its own deadline -> executes cleanly as the sole turn!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u2","transcript":"打开计算器"}"#)

        let u2Executed = await waitUntil(timeoutSeconds: 2.0) {
            capturedRequests.snapshot.count == 1 && state.phase == .listening && !session.isCommandRunnerActive
        }
        XCTAssertTrue(u2Executed, "Younger Utterance #2 completing within its deadline must succeed cleanly")
        XCTAssertTrue(capturedRequests.snapshot[0].contains("打开计算器"))
        XCTAssertFalse(capturedRequests.snapshot[0].contains("删除所有文件"))

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let timeoutEvents = records.filter { ($0["name"] as? String) == "voice.asr_final_timeout" }
        XCTAssertEqual(timeoutEvents.count, 1, "Single authority must emit exactly one voice.asr_final_timeout (no duplicates)")
        let timeoutEvent = try XCTUnwrap(timeoutEvents.first)
        XCTAssertEqual(timeoutEvent["utterance_id"] as? String, "u001")
        XCTAssertEqual(timeoutEvent["item_id"] as? String, "item_u1")
        XCTAssertEqual(timeoutEvent["connection_generation"] as? Int, 1)
        XCTAssertEqual(timeoutEvent["pending_count"] as? Int, 1)

        let droppedEvents = records.filter { ($0["name"] as? String) == "voice.asr_stale_final_dropped" }
        XCTAssertEqual(droppedEvents.count, 1)
        XCTAssertEqual(droppedEvents[0]["reason"] as? String, "timed_out_utterance")
        XCTAssertEqual(droppedEvents[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(droppedEvents[0]["item_id"] as? String, "item_u1")

        let wsErrors = records.filter { ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "error" }
        XCTAssertTrue(wsErrors.isEmpty, "Typed .asrCommitTimedOut must never tunnel through ws.event error")

        let turnStarts = records.filter { ($0["name"] as? String) == "turn.start" }
        XCTAssertEqual(turnStarts.count, 1)
        XCTAssertEqual(turnStarts[0]["utterance_ids"] as? [String], ["u002"])
    }

    // MARK: - 2. Typed .asrCommitTimedOut: Foreground Discards Speculation + Resets HUD; Background Never Clobbers

    @MainActor
    func testTypedASRCommitTimedOutDiscardsForegroundSpeculationAndStrictMatchProtectsNewerForeground() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue106-typed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")

        let cfg = EnvConfig(values: [
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            "SKYDIVE_POINTER_MARKER": "0",
        ])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let frame = try makeSolidFrame()
        let transport = Issue106SpeculativeMockTransport()
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // Verify DesktopSession fallback watchdog aligns cleanly with SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS.
        XCTAssertEqual(
            DesktopSession.resolveFallbackSpeechStoppedTimeoutSeconds(from: EnvConfig(values: [:])),
            DesktopSession.defaultSpeechStoppedFinalTimeoutSeconds,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            DesktopSession.resolveFallbackSpeechStoppedTimeoutSeconds(from: EnvConfig(values: [
                "SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS": "8.0"
            ])),
            10.0,
            accuracy: 1e-9,
            "Fallback watchdog must stay strictly above configured >5s ASR deadline"
        )
        XCTAssertEqual(
            DesktopSession.resolveFallbackSpeechStoppedTimeoutSeconds(from: EnvConfig(values: [
                "SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS": "0"
            ])),
            0.0,
            accuracy: 1e-9,
            "Disabling SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS must also disable fallback HUD watchdog"
        )
        let disabledDeadlineState = AppState()
        disabledDeadlineState.isVoiceActive = true
        disabledDeadlineState.phase = .listening
        let disabledDeadlineSession = DesktopSession(
            state: disabledDeadlineState,
            config: EnvConfig(values: ["SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: DesktopEnvironment(captureFrame: { _ in frame }, audioStart: {}, postActionSleep: { _ in })
        )
        disabledDeadlineSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_dis")
        disabledDeadlineSession.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_dis")
        XCTAssertFalse(
            disabledDeadlineSession.isSpeechStoppedWatchdogArmedForTesting,
            "Disabled ASR deadline (0) must NOT arm legacy 5s fallback watchdog"
        )

        // Subcase A: Foreground utterance u001 stops -> launches speculative turn -> typed .asrCommitTimedOut arrives for u001
        // MUST discard pendingSpeculativeTurn with reason "asr_final_timeout", cancel HUD watchdog, and reset HUD!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false, itemID: "item_1"), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")

        let spec1Launched = await waitUntil {
            await transport.startedSpeculativeIDs.count == 1 && session.hasPendingSpeculativeTurnForTesting
        }
        XCTAssertTrue(spec1Launched)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "utt_1", itemID: "item_1", connectionGeneration: 1),
            telemetryUtteranceID: "u001"
        )

        let spec1Discarded = await waitUntil { await transport.discardedSpeculativeIDs.count == 1 }
        XCTAssertTrue(spec1Discarded, "Foreground .asrCommitTimedOut must discard pendingSpeculativeTurn")
        XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting)
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.statusText, "正在聆听…")
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)

        // Subcase B: Newer foreground utterance u002 stops with active speculation -> stale/mismatched/nil timeouts MUST NEVER clobber u002!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: false, itemID: "item_2"), telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")

        let spec2Launched = await waitUntil {
            await transport.startedSpeculativeIDs.count == 2 && session.hasPendingSpeculativeTurnForTesting
        }
        XCTAssertTrue(spec2Launched)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        // 1) Older u001 timeout
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "utt_1", itemID: "item_1", connectionGeneration: 1),
            telemetryUtteranceID: "u001"
        )
        // 2) Mismatched nil telemetryUtteranceID while foreground carries u002
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "utt_2", itemID: "item_2", connectionGeneration: 1),
            telemetryUtteranceID: nil
        )
        // 3) Matching u002 telemetryUtteranceID but mismatched itemID
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "utt_other", itemID: "item_other", connectionGeneration: 1),
            telemetryUtteranceID: "u002"
        )
        // 4) Completely unidentified timeout (fail-closed)
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: nil, itemID: nil, connectionGeneration: 1),
            telemetryUtteranceID: nil
        )
        try await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertTrue(session.hasPendingSpeculativeTurnForTesting, "Background or mismatched .asrCommitTimedOut must NEVER discard foreground u002 speculation")
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing, "Background or mismatched .asrCommitTimedOut must NEVER clobber foreground u002 HUD")
        let discardsStillOne = await transport.discardedSpeculativeIDs.count
        XCTAssertEqual(discardsStillOne, 1)

        // Clean up u002 before Subcase C.
        session.interrupt(playCue: false)

        // Subcase C: Foreground timeout on u004 flushes earlier deferred fragment u003 cleanly.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u003")
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: false, itemID: "item_3"), telemetryUtteranceID: "u003")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u003")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u004")
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: true, itemID: "item_3"), telemetryUtteranceID: "u003")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u004")

        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "utt_4", itemID: nil, connectionGeneration: 1),
            telemetryUtteranceID: "u004"
        )
        let flushedU3 = await waitUntil(timeoutSeconds: 1.0) { await transport.sentTexts.count == 1 }
        XCTAssertTrue(flushedU3, "Foreground .asrCommitTimedOut on u004 must flush deferred u003 cleanly")
        let sentTexts = await transport.sentTexts
        XCTAssertTrue(sentTexts[0].contains("点新游戏"))

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let specOutcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertTrue(
            specOutcomes.contains { ($0["reason"] as? String) == "asr_final_timeout" && ($0["utterance_id"] as? String) == "u001" },
            "Discarded foreground speculative turn must log reason=asr_final_timeout"
        )
    }

    // MARK: - 3. Exact +1 Connection Generation & Reconnect Count, Stale-Gen Drops, and Optional<Double> Override

    func testStallRecoveryAndTransportDropIncrementConnectionGenerationByExactOneAndRespectOptionalConfig() async throws {
        // Verify Optional<Double> config override cleanly separates explicit 3.0 from nil (EnvConfig default).
        let envWithShortTimeout = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS": "0.5"
        ])
        let deferredConfig = AzureTranscriptionConfiguration()
        XCTAssertNil(deferredConfig.commitFinalTimeoutSeconds)
        XCTAssertEqual(deferredConfig.effectiveCommitFinalTimeoutSeconds(config: envWithShortTimeout), 0.5, accuracy: 1e-9)
        XCTAssertEqual(deferredConfig.effectiveCommitFinalTimeoutSeconds(config: EnvConfig(values: [:])), 3.0, accuracy: 1e-9)

        let explicitThreeConfig = AzureTranscriptionConfiguration(commitFinalTimeoutSeconds: 3.0)
        XCTAssertEqual(explicitThreeConfig.commitFinalTimeoutSeconds, 3.0)
        XCTAssertEqual(
            explicitThreeConfig.effectiveCommitFinalTimeoutSeconds(config: envWithShortTimeout),
            3.0,
            accuracy: 1e-9,
            "Explicit commitFinalTimeoutSeconds: 3.0 must NOT be overridden by EnvConfig"
        )

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue106-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")

        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com"])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let collector = Issue106EventCollector()

        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 0.08,
                stallRecoveryTimeoutThreshold: 2,
                stallRecoveryCooldownSeconds: 0.0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            reconnectBackoffSeconds: [0.01]
        )
        await client.setContextualEventHandler { event, uid in
            collector.append(event, utteranceID: uid)
        }

        try await client.connect()
        let gen1 = await client.currentConnectionGeneration()
        XCTAssertEqual(gen1, 1)
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_gen1"}}"#, connectionGeneration: gen1)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_gen1"}}"#, connectionGeneration: gen1)

        // Two consecutive timeouts on gen1 trigger stall recovery -> exact +1 connectionGeneration (1 -> 2) & exact +1 reconnectCount!
        try await client.commitAudioBuffer()
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_g1_a"}"#, connectionGeneration: gen1)
        try await Task.sleep(nanoseconds: 20_000_000)
        try await client.commitAudioBuffer()
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_g1_b"}"#, connectionGeneration: gen1)

        let recovered = await waitUntil(timeoutSeconds: 1.0) {
            let currentGen = await client.currentConnectionGeneration()
            return currentGen > gen1
        }
        XCTAssertTrue(recovered)

        let gen2 = await client.currentConnectionGeneration()
        let reconnectsAfterStall = await client.totalReconnectCount()
        XCTAssertEqual(gen2, gen1 + 1, "Stall recovery must bump connectionGeneration by exact +1 (not +2)")
        XCTAssertEqual(reconnectsAfterStall, 1, "Stall recovery must bump reconnectCount by exact +1 (not +2)")

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_gen2"}}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_gen2"}}"#, connectionGeneration: gen2)

        // Late gen1 Final is dropped cleanly.
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_g1_phantom","transcript":"旧代幽灵命令"}"#,
            connectionGeneration: gen1
        )
        XCTAssertTrue(collector.completedItems.isEmpty)

        // Fresh gen2 commit succeeds.
        try await client.commitAudioBuffer()
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_g2_ok"}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_g2_ok","transcript":"新连接正常命令"}"#,
            connectionGeneration: gen2
        )
        XCTAssertEqual(collector.completedItems.count, 1)
        XCTAssertEqual(collector.completedItems[0].transcript, "新连接正常命令")

        // Transport drop reconnect also bumps connectionGeneration by exact +1 (2 -> 3) & reconnectCount by exact +1 (1 -> 2)!
        await client.simulateTransportDropForTesting(reason: "synthetic_eof")
        let reconnectedGen3 = await waitUntil(timeoutSeconds: 1.0) {
            let currentGen = await client.currentConnectionGeneration()
            let handshake = await client.currentHandshakeState()
            return currentGen > gen2 && handshake == .awaitingSessionCreated
        }
        XCTAssertTrue(reconnectedGen3)
        let gen3 = await client.currentConnectionGeneration()
        let reconnectsAfterDrop = await client.totalReconnectCount()
        XCTAssertEqual(gen3, gen2 + 1, "Transport drop reconnect must bump connectionGeneration by exact +1 (not +2)")
        XCTAssertEqual(reconnectsAfterDrop, 2, "Transport drop reconnect must bump reconnectCount by exact +1")

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_gen3"}}"#, connectionGeneration: gen3)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_gen3"}}"#, connectionGeneration: gen3)
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_g2_stale","transcript":"掉线前的旧指令"}"#,
            connectionGeneration: gen2
        )
        XCTAssertEqual(collector.completedItems.count, 1)

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let staleDrops = records.filter {
            ($0["name"] as? String) == "voice.asr_stale_final_dropped"
                && ($0["reason"] as? String) == "stale_connection_generation"
        }
        XCTAssertEqual(staleDrops.count, 2)
        XCTAssertEqual(staleDrops[0]["event_connection_generation"] as? Int, 1)
        XCTAssertEqual(staleDrops[0]["current_connection_generation"] as? Int, 2)
        XCTAssertEqual(staleDrops[1]["event_connection_generation"] as? Int, 2)
        XCTAssertEqual(staleDrops[1]["current_connection_generation"] as? Int, 3)
    }

    // MARK: - 4. Un-Echoed Timed-Out #1 NEVER Hijacks #2's Valid `committed` Echo + Back-to-Back & VAD Discards

    func testUnEchoedTimedOutUtterance1NeverHijacksUtterance2AndBackToBackPlusDiscardsStayClean() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue106-nohijack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")

        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com"])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let clock = Issue106Clock(start: 2_000.0)
        let collector = Issue106EventCollector()

        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.03,
            speechStopThreshold: 0.015,
            silenceDurationMs: 80,
            minSpeechMs: 80,
            preRollChunks: 0,
            minOnsetFrames: 1,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 0.09,
                stallRecoveryTimeoutThreshold: 2
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.append(event, utteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)
        let farField40 = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
        let nearFieldA = makeSinePCM16(durationMs: 40, targetRMS: 0.05)
        let nearFieldB = makeSinePCM16(durationMs: 40, targetRMS: 0.11)

        // 1. Realistic mic floor + far-field + short burst (< 80ms) -> discarded cleanly with ZERO pending slots!
        for _ in 0..<3 { await client.appendAudioPCM16(floor40) }
        for _ in 0..<3 { await client.appendAudioPCM16(farField40) }
        for _ in 0..<2 { await client.appendAudioPCM16(floor40) }
        await client.appendAudioPCM16(nearFieldA) // 40ms < 80ms -> discarded short burst
        for _ in 0..<2 { await client.appendAudioPCM16(floor40) }
        let pendingAfterDiscards = await client.pendingASRCommits()
        XCTAssertTrue(pendingAfterDiscards.isEmpty, "Discarded/VAD-rejected utterances must never leak pending slots")

        // 2. Utterance #1 commits on gen 1, server never echoes `committed` within deadline (boundItemID == nil) ->
        //    MUST immediately trigger generation isolation (gen 1 -> gen 2, exact +1) so ambiguous gen 1 FIFO cannot poison #2!
        let gen1 = await client.currentConnectionGeneration()
        XCTAssertEqual(gen1, 1)
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(nearFieldA) }
        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(floor40) }
        let isolated = await waitUntil(timeoutSeconds: 1.0) {
            let timedOut = await client.timedOutASRCommitCount()
            let currentGen = await client.currentConnectionGeneration()
            return timedOut == 1 && currentGen == gen1 + 1
        }
        XCTAssertTrue(isolated, "Unacknowledged commit timeout (boundItemID == nil) must immediately isolate generation")
        let gen2 = await client.currentConnectionGeneration()
        XCTAssertEqual(gen2, 2)

        // Reconnect handshake completes on clean gen 2.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_clean_g2"}}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_clean_g2"}}"#, connectionGeneration: gen2)

        // 3. Healthy Utterance #2 commits on gen 2 (unbound while awaiting its own `committed` echo).
        //    Codex inverse race: Utterance #1's DELAYED `committed("item_u1_delayed")` & `completed("item_u1_delayed")`
        //    arrive from stale gen 1 BEFORE #2's `committed("item_u2_valid")` arrives on gen 2!
        //    Delayed #1 MUST be dropped cleanly and NEVER bind onto #2 or deliver #1's transcript as #2!
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(nearFieldB) }
        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(floor40) }
        let pendingU2 = await client.pendingASRCommits()
        XCTAssertEqual(pendingU2.count, 1)
        XCTAssertEqual(pendingU2[0].connectionGeneration, gen2)
        XCTAssertNil(pendingU2[0].itemID)
        let uid2 = try XCTUnwrap(pendingU2[0].telemetryUtteranceID)

        // Inject delayed gen 1 `committed` + `completed` for #1 while #2 is still unbound on gen 2!
        await client.handleServerEventJSON(
            #"{"type":"input_audio_buffer.committed","item_id":"item_u1_delayed"}"#,
            connectionGeneration: gen1
        )
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u1_delayed","transcript":"迟到的超时第一句"}"#,
            connectionGeneration: gen1
        )
        let pendingU2AfterStaleGen1 = await client.pendingASRCommits()
        XCTAssertEqual(pendingU2AfterStaleGen1.count, 1)
        XCTAssertNil(pendingU2AfterStaleGen1[0].itemID, "Delayed gen 1 committed echo must NEVER bind onto healthy gen 2 Utterance #2")
        XCTAssertTrue(collector.completedItems.isEmpty, "Delayed gen 1 completed Final must NEVER deliver")

        // Now gen 2's own `committed("item_u2_valid")` + `completed("item_u2_valid")` arrive -> #2 succeeds cleanly!
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u2_valid"}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u2_valid","transcript":"打开浏览器"}"#, connectionGeneration: gen2)

        XCTAssertEqual(collector.completedItems.count, 1)
        XCTAssertEqual(collector.completedItems[0].itemID, "item_u2_valid")
        XCTAssertEqual(collector.completedItems[0].transcript, "打开浏览器")
        XCTAssertEqual(collector.completedItems[0].utteranceID, uid2)
        XCTAssertEqual(try XCTUnwrap(collector.completedItems[0].metrics).peakRMS, 0.11, accuracy: 0.002)

        // 4. Normal back-to-back Utterances #3 and #4 both complete within deadline with exact utterance_id & metrics!
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(nearFieldA) }
        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(floor40) }
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(nearFieldB) }
        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(floor40) }
        let pendingBackToBack = await client.pendingASRCommits()
        XCTAssertEqual(pendingBackToBack.count, 2)
        let uid3 = try XCTUnwrap(pendingBackToBack[0].telemetryUtteranceID)
        let uid4 = try XCTUnwrap(pendingBackToBack[1].telemetryUtteranceID)
        XCTAssertNotEqual(uid3, uid4)

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u3"}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u4"}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u3","transcript":"向左移动"}"#, connectionGeneration: gen2)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u4","transcript":"点击确认"}"#, connectionGeneration: gen2)

        XCTAssertEqual(collector.completedItems.count, 3)
        XCTAssertEqual(collector.completedItems[1].utteranceID, uid3)
        XCTAssertEqual(collector.completedItems[1].transcript, "向左移动")
        XCTAssertEqual(try XCTUnwrap(collector.completedItems[1].metrics).peakRMS, 0.05, accuracy: 0.002)
        XCTAssertEqual(collector.completedItems[2].utteranceID, uid4)
        XCTAssertEqual(collector.completedItems[2].transcript, "点击确认")
        XCTAssertEqual(try XCTUnwrap(collector.completedItems[2].metrics).peakRMS, 0.11, accuracy: 0.002)

        let pendingAtEnd = await client.pendingASRCommits()
        XCTAssertTrue(pendingAtEnd.isEmpty)
        let consecutiveTimeouts = await client.consecutiveASRCommitTimeouts()
        XCTAssertEqual(consecutiveTimeouts, 0)

        // 5. Second unacknowledged timeout INSIDE the default 10s stall-recovery cooldown MUST STILL immediately
        //    isolate gen 2 (dropping delayed gen 2 `committed`/`completed` frames) while throttling WS reconnect!
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(nearFieldA) }
        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(floor40) }
        let isolatedDuringCooldown = await waitUntil(timeoutSeconds: 1.0) {
            let handshake = await client.currentHandshakeState()
            let pending = await client.pendingASRCommits()
            return handshake == .awaitingSessionCreated && pending.isEmpty
        }
        XCTAssertTrue(isolatedDuringCooldown, "2nd unacknowledged timeout within 10s cooldown must still isolate generation immediately")
        let reconnectsDuringCooldown = await client.totalReconnectCount()
        XCTAssertEqual(reconnectsDuringCooldown, 1, "WebSocket reconnect itself must remain throttled during 10s cooldown")

        // Delayed gen 2 frames arriving during the throttled window MUST be dropped cleanly!
        await client.handleServerEventJSON(
            #"{"type":"input_audio_buffer.committed","item_id":"item_g2_cooldown_delayed"}"#,
            connectionGeneration: gen2
        )
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_g2_cooldown_delayed","transcript":"冷却期内旧代延迟命令"}"#,
            connectionGeneration: gen2
        )
        XCTAssertEqual(collector.completedItems.count, 3, "Delayed gen 2 Final during cooldown isolation must NEVER deliver")

        // Cleanly cancel pending cooldown reconnect task before tearing down test.
        await client.disconnect()

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let stallEvents = records.filter { ($0["name"] as? String) == "voice.asr_stall_recovery_triggered" }
        XCTAssertEqual(stallEvents.count, 2)
        XCTAssertEqual(stallEvents[0]["reason"] as? String, "asr_commit_unacknowledged_timeout")
        XCTAssertEqual(stallEvents[1]["reason"] as? String, "asr_commit_unacknowledged_timeout")
        XCTAssertEqual(stallEvents[1]["throttled_by_cooldown"] as? Bool, true)
        let staleDrops = records.filter { ($0["name"] as? String) == "voice.asr_stale_final_dropped" }
        XCTAssertEqual(staleDrops.count, 2)
        XCTAssertEqual(staleDrops[0]["reason"] as? String, "stale_connection_generation")
        XCTAssertEqual(staleDrops[0]["item_id"] as? String, "item_u1_delayed")
        XCTAssertEqual(staleDrops[1]["reason"] as? String, "stale_connection_generation")
        XCTAssertEqual(staleDrops[1]["item_id"] as? String, "item_g2_cooldown_delayed")
    }
}
