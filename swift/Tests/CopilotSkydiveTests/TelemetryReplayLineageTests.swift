import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor LineageMockRealtimeTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var sentUserMessages: [String] = []
    private(set) var sentImageCounts: [Int] = []
    private var scriptedRounds: [[String]] = []

    nonisolated var supportsSpeculativeResponses: Bool { false }
    nonisolated var speculativeSkipReason: String? { nil }

    func setScriptedRounds(_ rounds: [[String]]) {
        scriptedRounds = rounds
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    nonisolated func reserveResponseGeneration() -> UInt64 {
        return 1
    }

    func connected() async -> Bool { true }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}

    func connect() async throws {
        handler?(.connected(backend: "responses-mock"))
    }

    func disconnect() async {}
    func startVoiceTranscription() async throws {}
    func stopVoiceTranscription() async {}
    func appendAudioPCM16(_ data: Data) async {}
    func commitAudioBuffer() async {}
    func clearAudioBuffer() async {}
    func cancelResponse() async {}
    func updateSessionContext(instructions: String, pictureWidth: Int, pictureHeight: Int, pointsPerPixel: Double) async {}
    func compactAfterCompletedTurn() async {}
    func rollbackAbortedTurn() async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        try await sendUserText(text, attachedImages: images, triggerResponse: triggerResponse, responseGeneration: nil)
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws {
        let roundIndex = sentUserMessages.count
        sentUserMessages.append(text)
        sentImageCounts.append(attachedImages.count)
        guard triggerResponse, roundIndex < scriptedRounds.count else { return }
        let deltas = scriptedRounds[roundIndex]
        let callback = handler
        Task {
            callback?(.responseCreated)
            for delta in deltas {
                callback?(.assistantTextDelta(delta))
            }
            callback?(.responseDone)
        }
    }
}

private final class LineagePredictor: AcousticTurnPredictor, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Double]

    init(probabilities: [Double]) {
        self.queue = probabilities
    }

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        lock.withLock {
            guard !queue.isEmpty else { return 0.96 }
            return queue.removeFirst()
        }
    }
}

private final class LineageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    init(start: TimeInterval) { self.current = start }
    var now: TimeInterval { lock.withLock { current } }
    func advance(ms: Double) { lock.withLock { current += ms / 1000.0 } }
}

final class TelemetryReplayLineageTests: XCTestCase {
    private func readRecords(from url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return try content
            .split(separator: "\n")
            .map { line in
                let data = Data(line.utf8)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
    }

    private func makeTestFrame(pictureW: Int = 1056, pictureH: Int = 594, encodedH: Int = 714) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pictureW,
            height: encodedH,
            bitsPerComponent: 8,
            bytesPerRow: pictureW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "TelemetryReplayLineageTests", code: 1)
        }
        ctx.setFillColor(CGColor(red: 0.15, green: 0.25, blue: 0.35, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: pictureW, height: encodedH))
        guard let cgImg = ctx.makeImage() else {
            throw NSError(domain: "TelemetryReplayLineageTests", code: 2)
        }
        let jpeg = try ScreenCaptureManager.shared.encodeJPEG(cgImg, quality: 0.5)
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1440,
            screenHeight: 900,
            imageWidth: pictureW,
            imageHeight: pictureH,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: cgImg,
            jpegData: jpeg,
            geometry: geom,
            thumbnail: Array(repeating: 42, count: 64),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeSinePCM16(durationMs: Int, targetRMS: Double) -> Data {
        let sampleRate = 24_000
        let count = sampleRate * durationMs / 1000
        let amplitude = min(32767.0, targetRMS * 32768.0 * sqrt(2.0))
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(sampleRate)
            let sample = Int16(clamping: Int((sin(phase) * amplitude).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Fractional-second ts, elapsed_ms, monotonic seq, and turnOverride

    func testTelemetryLoggerSubmillisecondTimestampsElapsedMsMonotonicSeqAndTurnOverride() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-basic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let url = try XCTUnwrap(logger.fileURL)

        logger.logSessionStart(backend: "responses", model: "gpt-4.1", voiceHotkey: "⌃⌥Space")
        let t1 = logger.newTurn(source: "voice", prompt: "open notes", frontmostApp: "Finder", utteranceIDs: ["u001"])
        XCTAssertEqual(t1, 1)
        let round1 = logger.beginLLMRound()
        XCTAssertEqual(round1.round, 1)
        XCTAssertEqual(round1.callID, "t001-r01")

        // Asynchronous callback attributed explicitly to turn 1 after turn 2 has already started.
        let t2 = logger.newTurn(source: "text", prompt: "second turn")
        XCTAssertEqual(t2, 2)
        logger.logEvent("async.late_metric", fields: ["tag": "late"], turnOverride: t1)
        logger.finishTurn(status: "completed", interrupted: false)
        logger.flush()

        let records = try readRecords(from: url)
        XCTAssertEqual(records.count, 5)

        let fractionalRegex = try NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#)
        var prevSeq = 0
        var prevSessionElapsed = -1.0
        for rec in records {
            let ts = try XCTUnwrap(rec["ts"] as? String)
            let range = NSRange(ts.startIndex..., in: ts)
            XCTAssertNotNil(
                fractionalRegex.firstMatch(in: ts, range: range),
                "Expected fractional-second ISO8601 ts, got '\(ts)'"
            )
            XCTAssertNotNil(rec["mono_ns"])

            let seq = try XCTUnwrap(rec["seq"] as? Int)
            XCTAssertEqual(seq, prevSeq + 1, "seq must increment strictly by 1")
            prevSeq = seq

            let sessionElapsed = (rec["session_elapsed_ms"] as? Double) ?? (rec["elapsed_ms"] as? Double)
            let unwrappedElapsed = try XCTUnwrap(sessionElapsed)
            XCTAssertGreaterThanOrEqual(unwrappedElapsed, 0.0)
            XCTAssertGreaterThanOrEqual(unwrappedElapsed, prevSessionElapsed)
            prevSessionElapsed = unwrappedElapsed
        }

        // Verify turn.start utterance_ids and turnOverride preservation.
        let turn1Start = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.start" && ($0["turn"] as? Int) == 1 })
        XCTAssertEqual(turn1Start["utterance_ids"] as? [String], ["u001"])

        let lateEvt = try XCTUnwrap(records.first { ($0["name"] as? String) == "async.late_metric" })
        XCTAssertEqual(lateEvt["turn"] as? Int, 1, "turnOverride must bind async event to immutable turn 1")

        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertNotNil(turnEnd["elapsed_ms"], "turn.end must keep its turn-duration elapsed_ms")
        XCTAssertNotNil(turnEnd["session_elapsed_ms"], "turn.end must also record session_elapsed_ms")
    }

    // MARK: - 2. Multi-round continuation lineage, screenshot binding, encoded_w/h, and assistant.reply separation

    @MainActor
    func testMultiRoundContinuationLineageCallIDScreenshotBindingAndCleanAssistantReplySeparation() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-multiround-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true,
            eventsFileURL: eventsURL
        )
        let frame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 714)
        let transport = LineageMockRealtimeTransport()
        // Round 1: prose + key press + sleep (triggers continuation Round 2).
        // Round 2: pure DSL command + stop (ZERO prose -> must NOT emit duplicate assistant.reply).
        await transport.setScriptedRounds([
            ["Starting move.\npress left\nsleep 10\n"],
            ["press right\nstop\n"],
        ])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { _, _ in true },
            lumaChanged: { true },
            postActionSleep: { _ in }
        )
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: env
        )
        await session.wireRealtimeEventsForTesting()

        session.submitTextPrompt("Play two moves")
        let finished = await waitUntil(timeoutSeconds: 4.0) {
            let sent = await transport.sentUserMessages.count
            return sent == 2 && !session.isCommandRunnerActive && state.phase == .idle
        }
        XCTAssertTrue(finished, "Expected 2-round continuation turn to complete cleanly")
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let framesDir = try XCTUnwrap(logger.framesDirURL)

        // Round 1 outbound turn.input
        let turnInput = try XCTUnwrap(records.first {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        })
        XCTAssertEqual(turnInput["direction"] as? String, "out")
        XCTAssertEqual(turnInput["round"] as? Int, 1)
        XCTAssertEqual(turnInput["call_id"] as? String, "t001-r01")
        XCTAssertEqual(turnInput["trigger"] as? String, "initial")
        XCTAssertEqual(turnInput["picture_w"] as? Int, 1056)
        XCTAssertEqual(turnInput["picture_h"] as? Int, 594)
        XCTAssertEqual(turnInput["encoded_w"] as? Int, 1056)
        XCTAssertEqual(turnInput["encoded_h"] as? Int, 714)
        let round1Shot = try XCTUnwrap(turnInput["screenshot"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: framesDir.appendingPathComponent(round1Shot).path))

        // Round 2 outbound continuation.input
        let contInput = try XCTUnwrap(records.first {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "continuation.input"
        })
        XCTAssertEqual(contInput["direction"] as? String, "out")
        XCTAssertEqual(contInput["round"] as? Int, 2)
        XCTAssertEqual(contInput["call_id"] as? String, "t001-r02")
        XCTAssertEqual(contInput["trigger"] as? String, "continuation")
        XCTAssertEqual(contInput["picture_w"] as? Int, 1056)
        XCTAssertEqual(contInput["picture_h"] as? Int, 594)
        XCTAssertEqual(contInput["encoded_w"] as? Int, 1056)
        XCTAssertEqual(contInput["encoded_h"] as? Int, 714)
        let round2Shot = try XCTUnwrap(contInput["screenshot"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: framesDir.appendingPathComponent(round2Shot).path))

        // Verify response.created, first_token, tool.call, raw_wire, response.done all carry matching round/call_id.
        let created = records.filter { ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "response.created" }
        XCTAssertEqual(created.compactMap { $0["call_id"] as? String }, ["t001-r01", "t001-r02"])

        let firstTokens = records.filter { ($0["name"] as? String) == "assistant.first_token" }
        XCTAssertEqual(firstTokens.compactMap { $0["call_id"] as? String }, ["t001-r01", "t001-r02"])

        let rawWires = records.filter { ($0["name"] as? String) == "assistant.raw_wire" }
        XCTAssertEqual(rawWires.compactMap { $0["call_id"] as? String }, ["t001-r01", "t001-r02"])
        XCTAssertEqual(rawWires.compactMap { $0["truncated"] as? Bool }, [false, false])

        let doneEvents = records.filter { ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "response.done" }
        XCTAssertEqual(doneEvents.compactMap { $0["call_id"] as? String }, ["t001-r01", "t001-r02"])

        let toolCalls = records.filter { ($0["name"] as? String) == "tool.call" }
        let r1Tools = toolCalls.filter { ($0["call_id"] as? String) == "t001-r01" }.compactMap { $0["tool"] as? String }
        let r2Tools = toolCalls.filter { ($0["call_id"] as? String) == "t001-r02" }.compactMap { $0["tool"] as? String }
        XCTAssertEqual(r1Tools, ["press", "sleep"])
        XCTAssertEqual(r2Tools, ["press", "stop"])

        // Requirement 4: assistant.reply MUST ONLY be emitted for Round 1 (real prose), NOT Round 2 (pure DSL).
        let replies = records.filter { ($0["name"] as? String) == "assistant.reply" }
        XCTAssertEqual(replies.count, 1, "Pure-DSL Round 2 must NOT copy raw_wire into assistant.reply")
        XCTAssertEqual(replies[0]["call_id"] as? String, "t001-r01")
        XCTAssertEqual(replies[0]["text"] as? String, "Starting move.")

        session.interrupt(playCue: false)
    }

    // MARK: - 3. Voice utterance_id across speech_started / speech_stopped / deferred coalescing / turn.start

    @MainActor
    func testVoiceUtteranceIDLineageAcrossSpeechBoundariesDeferredCoalescingAndTurnStart() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let frame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594)
        let transport = LineageMockRealtimeTransport()
        await transport.setScriptedRounds([["stop\n"], ["stop\n"]])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            postActionSleep: { _ in }
        )
        let state = AppState()
        state.isVoiceActive = true
        state.phase = .listening
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: env
        )
        await session.wireRealtimeEventsForTesting()

        let metrics = SpeechUtteranceMetrics(peakRMS: 0.08, meanRMS: 0.05, speechDurationMs: 400, frameCount: 10)

        // Utterance u001 stops, u002 starts before u001 final arrives -> u001 deferred -> u002 submits coalesced turn 1.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("New game", isFinal: false, itemID: "item_1"))
        session.dispatchEventForTesting(.speechStopped)

        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("New game", isFinal: true, utteranceMetrics: metrics, itemID: "item_1"))
        session.dispatchEventForTesting(.userTranscript("then left", isFinal: false, itemID: "item_2"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("then left", isFinal: true, utteranceMetrics: metrics, itemID: "item_2"))

        let turn1Done = await waitUntil {
            let sent = await transport.sentUserMessages.count
            return sent == 1 && state.phase == .listening
        }
        XCTAssertTrue(turn1Done)

        // Single utterance u003 -> turn 2 has utterance_ids == ["u003"].
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("scroll down", isFinal: true, utteranceMetrics: metrics, itemID: "item_3"))

        let turn2Done = await waitUntil {
            let sent = await transport.sentUserMessages.count
            return sent == 2 && state.phase == .listening
        }
        XCTAssertTrue(turn2Done)
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let started = records.filter { ($0["name"] as? String) == "voice.speech_started" }
        let stopped = records.filter { ($0["name"] as? String) == "voice.speech_stopped" }
        XCTAssertEqual(started.compactMap { $0["utterance_id"] as? String }, ["u001", "u002", "u003"])
        XCTAssertEqual(stopped.compactMap { $0["utterance_id"] as? String }, ["u001", "u002", "u003"])

        let deferred = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.fragment_deferred_while_speaking" })
        XCTAssertEqual(deferred["utterance_id"] as? String, "u001")

        let coalesced = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.unacted_coalesced" })
        XCTAssertEqual(coalesced["utterance_id"] as? String, "u002")
        XCTAssertEqual(coalesced["utterance_ids"] as? [String], ["u001", "u002"])

        let turnStarts = records.filter { ($0["name"] as? String) == "turn.start" }
        XCTAssertEqual(turnStarts.count, 2)
        XCTAssertEqual(turnStarts[0]["utterance_ids"] as? [String], ["u001", "u002"])
        XCTAssertEqual(turnStarts[1]["utterance_ids"] as? [String], ["u003"])

        session.interrupt(playCue: false)
    }

    // MARK: - 4. AzureTranscriptionClient attaches utterance_id to smart_turn.probe, vad.utterance_metrics, voice.partial_shadow_eval

    func testAzureTranscriptionClientAttachesUtteranceIDToProbeMetricsAndShadowEval() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let url = try XCTUnwrap(telemetry.fileURL)
        let clock = LineageClock(start: 200.0)
        let predictor = LineagePredictor(probabilities: [0.97])

        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech40 = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open safari"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_asr_1"}"#)
        clock.advance(ms: 180)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_asr_1","transcript":"Open Safari."}"#)
        telemetry.flush()

        let records = try readRecords(from: url)
        let probe = try XCTUnwrap(records.first { ($0["name"] as? String) == "smart_turn.probe" })
        let metrics = try XCTUnwrap(records.first { ($0["name"] as? String) == "vad.utterance_metrics" })
        let shadow = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.partial_shadow_eval" })

        XCTAssertEqual(probe["utterance_id"] as? String, "u001")
        XCTAssertEqual(metrics["utterance_id"] as? String, "u001")
        XCTAssertEqual(shadow["utterance_id"] as? String, "u001")
    }
}
