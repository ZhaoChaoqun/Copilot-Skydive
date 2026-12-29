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

private actor LineagePromoteGateTransport: RealtimeTransport {
    let inner: ResponsesClient
    private var onPromotePaused: (@Sendable () -> Void)?
    private var resumePromoteContinuation: CheckedContinuation<Void, Never>?

    init(inner: ResponsesClient) {
        self.inner = inner
    }

    func setOnPromotePaused(_ callback: @escaping @Sendable () -> Void) {
        self.onPromotePaused = callback
    }

    func releasePromote() {
        resumePromoteContinuation?.resume()
        resumePromoteContinuation = nil
    }

    nonisolated var supportsSpeculativeResponses: Bool { inner.supportsSpeculativeResponses }
    nonisolated var speculativeSkipReason: String? { inner.speculativeSkipReason }
    nonisolated var rateLimitGate: ResponsesRateLimitGate? { inner.rateLimitGate }
    nonisolated func reserveResponseGeneration() -> UInt64? { inner.reserveResponseGeneration() }
    nonisolated func confirmPromotedSpeculativeAdoption(
        responseGeneration: UInt64,
        turn: Int,
        round: Int,
        callID: String
    ) {
        inner.confirmPromotedSpeculativeAdoption(
            responseGeneration: responseGeneration,
            turn: turn,
            round: round,
            callID: callID
        )
    }
    nonisolated func abortPromotedSpeculativeAdoption(responseGeneration: UInt64) {
        inner.abortPromotedSpeculativeAdoption(responseGeneration: responseGeneration)
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        await inner.setEventHandler(handler)
    }
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        await inner.setVersionedEventHandler(handler)
    }
    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func connected() async -> Bool { await inner.connected() }
    func appendAudioPCM16(_ pcmData: Data) async { await inner.appendAudioPCM16(pcmData) }
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        try await inner.sendUserText(text, attachedJPEG: attachedJPEG, triggerResponse: triggerResponse)
    }
    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws {
        try await inner.sendUserText(
            text,
            attachedImages: attachedImages,
            triggerResponse: triggerResponse,
            responseGeneration: responseGeneration
        )
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        try await inner.sendScreenAttachment(jpeg, caption: caption)
    }
    func createResponse() async throws { try await inner.createResponse() }
    func cancelResponse() async { await inner.cancelResponse() }
    func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        await inner.matchesSyncedPictureGeometry(
            pictureWidth: pictureWidth,
            pictureHeight: pictureHeight,
            displayPointsPerPixel: displayPointsPerPixel,
            cursorSpeedPreset: cursorSpeedPreset
        )
    }
    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment]) async -> UUID? {
        await inner.startSpeculativeResponse(text, attachedImages: attachedImages)
    }
    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        await inner.startSpeculativeResponse(
            text,
            attachedImages: attachedImages,
            utteranceID: utteranceID,
            attempt: attempt
        )
    }
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? {
        inner.lastSpeechStoppedPartialTranscript(forUtteranceID: utteranceID)
    }
    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        let result = await inner.promoteSpeculativeResponse(id: id)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.resumePromoteContinuation = cont
            self.onPromotePaused?()
        }
        return result
    }
    func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async {
        await inner.abortSpeculativePromotion(id: id, responseGeneration: responseGeneration)
    }
    func discardSpeculativeResponse(id: UUID) async { await inner.discardSpeculativeResponse(id: id) }
    func cancelPromotedSpeculativeResponse(id: UUID) async { await inner.cancelPromotedSpeculativeResponse(id: id) }
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        await inner.syncPictureGeometry(
            pictureWidth: pictureWidth,
            pictureHeight: pictureHeight,
            displayPointsPerPixel: displayPointsPerPixel,
            cursorSpeedPreset: cursorSpeedPreset
        )
    }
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

    private func makeTestFrame(
        pictureW: Int = 1056,
        pictureH: Int = 594,
        encodedH: Int = 714,
        red: CGFloat = 0.15,
        green: CGFloat = 0.25,
        blue: CGFloat = 0.35
    ) throws -> CapturedFrame {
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
        ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1.0))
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

    // MARK: - 5. P1-1: Concurrent producers emitting short events + 4000-char Wire lines maintain strict FIFO seq order

    func testConcurrentProducersEmitStrictlyMonotonicSeqInRawJSONLFileOrder() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-concurrent-seq-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL,
            asyncIOOverride: true
        )

        let workerCount = 6
        let eventsPerWorker = 40
        let longWirePayload = String(repeating: "move 120,240\n", count: 350) // > 4000 chars
        let group = DispatchGroup()

        for worker in 0..<workerCount {
            let queue = DispatchQueue(label: "test.telemetry.producer.\(worker)", qos: .userInitiated)
            group.enter()
            queue.async {
                defer { group.leave() }
                for idx in 0..<eventsPerWorker {
                    if idx.isMultiple(of: 2) {
                        logger.logAssistantRawWire("\(longWirePayload)#w\(worker)-\(idx)")
                    } else {
                        logger.logEvent("probe.short", fields: ["worker": worker, "idx": idx])
                    }
                }
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10.0), .success)
        logger.flush()

        // Read raw JSONL lines WITHOUT sorting — seq must be strictly 1, 2, 3, ..., N in file order.
        let records = try readRecords(from: eventsURL)
        let expectedCount = workerCount * eventsPerWorker
        XCTAssertEqual(records.count, expectedCount)
        let rawSeqs = records.compactMap { $0["seq"] as? Int }
        XCTAssertEqual(rawSeqs, Array(1...expectedCount), "seq in raw JSONL file order must be strictly increasing 1..N without sorting")
    }

    // MARK: - 6. P1-2 + P2-1: Queued speechStarted (u001, u002) & late Final for A never steal or clear B's UID

    @MainActor
    func testQueuedSpeechStartedEventsAndLateFinalDuringActiveTurnPreserveImmutableUtteranceIDs() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-immutable-uid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let cfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_POINTER_MARKER": "0",
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
        ])
        let logger = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let clock = LineageClock(start: 300.0)
        let asrClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .serverVAD(type: "server_vad", silenceDurationMs: 500),
                vadConfiguration: .default
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: logger,
            nowProvider: { clock.now }
        )

        actor ControlledSSEGate {
            private var continuations: [AsyncThrowingStream<Data, Error>.Continuation] = []
            private(set) var requestCount = 0

            func openStream() -> ResponsesHTTPStreamResponse {
                requestCount += 1
                var captured: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    captured = cont
                }
                continuations.append(captured)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }

            func complete(index: Int, responseID: String, text: String = "stop\n") {
                guard index < continuations.count else { return }
                let sse =
                    "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}\n\n" +
                    "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\(String(data: try! JSONSerialization.data(withJSONObject: [text]), encoding: .utf8)!.dropFirst().dropLast())}\n\n" +
                    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":500,\"output_tokens\":8,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
                    "data: [DONE]\n\n"
                continuations[index].yield(Data(sse.utf8))
                continuations[index].finish()
            }

            func finishAll() {
                for cont in continuations {
                    cont.finish()
                }
            }
        }

        let sseGate = ControlledSSEGate()
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "lineage-immutable-uid",
            telemetry: logger,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { _ in
                await sseGate.openStream()
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: logger,
            transcriptionClient: asrClient,
            responsesClient: responsesClient
        )
        let frame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594)
        let state = AppState()
        state.isVoiceActive = true
        state.phase = .listening
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        try await transport.connect()

        // Connect ASR in serverVAD mode (simulate session handshake asynchronously via outboundSenderOverride).
        let voiceConnectTask = Task { try await transport.connectVoiceIfNeeded() }
        try? await Task.sleep(nanoseconds: 25_000_000)
        await asrClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await asrClient.handleServerEventJSON(#"{"type":"session.updated"}"#)
        try await voiceConnectTask.value

        // Start active Turn 1 and hold its SSE stream open so hasActiveTurn == true.
        session.submitTextPrompt("Hold turn 1 active")
        let turn1Started = await waitUntil { await sseGate.requestCount == 1 }
        XCTAssertTrue(turn1Started)

        // Rapidly queue Utterance A (u001) start+stop AND Utterance B (u002) start BEFORE MainActor drains,
        // then deliver A's late filler Final ("嗯好的") while B (u002) is active!
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await asrClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_A","transcript":"嗯好的"}"#)
        clock.advance(ms: 200)
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped","item_id":"item_A"}"#)
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_A"}"#)

        // B starts before A's Final arrives -> ASR allocates u002.
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await asrClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_B","transcript":"open calculator"}"#)

        // Late Final for A arrives while B (u002) is active and Turn 1 is still active!
        clock.advance(ms: 120)
        await asrClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_A","transcript":"嗯好的"}"#)

        // B steers the active text task; its continuation must have only B's speech identity.
        clock.advance(ms: 220)
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped","item_id":"item_B"}"#)
        await asrClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_B"}"#)
        clock.advance(ms: 120)
        await asrClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_B","transcript":"open calculator"}"#)

        let turn2Started = await waitUntil(timeoutSeconds: 4.0) { await sseGate.requestCount == 2 }
        XCTAssertTrue(turn2Started, "Substantive utterance B must start Turn 2")
        await sseGate.complete(index: 1, responseID: "resp_turn_2")
        let turn2Finished = await waitUntil(timeoutSeconds: 4.0) { !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(turn2Finished)

        // Also verify P2-1 symmetric clearing on empty Final, watchdog timeout, and mute cancel.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u090")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u090")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u090")

        session.speechStoppedFinalTimeoutSeconds = 0.03
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u091")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u091")
        try? await Task.sleep(nanoseconds: 80_000_000)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u092")
        session.toggleMute()
        session.toggleMute()
        // If activeVoiceTelemetryUtteranceID was cleared symmetrically on mute, a bare .speechStopped must NOT reuse u092.
        session.dispatchEventForTesting(.speechStopped)

        await sseGate.finishAll()
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let startedUIDs = records
            .filter { ($0["name"] as? String) == "voice.speech_started" }
            .compactMap { $0["utterance_id"] as? String }
        XCTAssertEqual(Array(startedUIDs.prefix(2)), ["u001", "u002"], "DesktopSession must match ASR u001/u002 without skew")

        let stoppedUIDs = records
            .filter { ($0["name"] as? String) == "voice.speech_stopped" }
            .compactMap { $0["utterance_id"] as? String }
        XCTAssertEqual(Array(stoppedUIDs.prefix(2)), ["u001", "u002"])

        let shadowUIDs = records
            .filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
            .compactMap { $0["utterance_id"] as? String }
        XCTAssertEqual(shadowUIDs, ["u001", "u002"], "ASR shadow eval UIDs must match u001 and u002 in order")

        let ignored = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.barge_in_ignored" })
        XCTAssertEqual(ignored["utterance_id"] as? String, "u001", "Late Final for A must keep A's immutable u001 and never steal B's u002")

        let steering = try XCTUnwrap(records.first {
            ($0["event_type"] as? String) == "continuation.input" && ($0["trigger"] as? String) == "voice_steering"
        })
        XCTAssertEqual(steering["utterance_ids"] as? [String], ["u002"], "A's late Final must never clear B's u002")
        XCTAssertEqual(steering["turn"] as? Int, 1)
        XCTAssertEqual(records.filter { ($0["name"] as? String) == "turn.start" }.count, 1)

        let emptyEvt = try XCTUnwrap(records.first { ($0["name"] as? String) == "transcription.empty_completed" })
        XCTAssertEqual(emptyEvt["utterance_id"] as? String, "u090")
        let timeoutEvt = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.speech_stopped_timeout" })
        XCTAssertEqual(timeoutEvt["utterance_id"] as? String, "u091")
        XCTAssertNotEqual(stoppedUIDs.last, "u092", "Mute cancel must clear activeVoiceTelemetryUtteranceID symmetrically")

        session.interrupt(playCue: false)
    }

    // MARK: - 7. P1-3: Six consecutive unacted voice barge-ins + >10s expiry keep turn.start.utterance_ids in lockstep

    @MainActor
    func testSixConsecutiveUnactedVoiceBargeInsAndExpiryKeepTurnStartUtteranceIDsInLockstep() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-unacted-lockstep-\(UUID().uuidString)", isDirectory: true)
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
        // Transport scripts ZERO completions so every turn stays active & unacted when barged in!
        let transport = LineageMockRealtimeTransport()
        let clock = LineageClock(start: 100.0)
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
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { clock.now }
        await session.wireRealtimeEventsForTesting()

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.09, meanRMS: 0.05, speechDurationMs: 350, frameCount: 9)
        let words = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"]
        for (idx, word) in words.enumerated() {
            let uid = String(format: "u%03d", idx + 1)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
            session.dispatchEventForTesting(
                .userTranscript(word, isFinal: true, utteranceMetrics: nearField, itemID: "item_\(idx + 1)"),
                telemetryUtteranceID: uid
            )
            clock.advance(ms: 1000.0) // +1s per barge-in (t = 100, 101, 102, 103, 104, 105 -> now 106)
        }

        // Advance +8.0s (still within the 15.0s default continuous-speech window):
        // zeta(105) is pushed into the buffer (maxFragments == 4 evicts beta/u002),
        // keeping gamma/u003, delta/u004, epsilon/u005, zeta/u006 + eta/u007 in lockstep!
        clock.advance(ms: 8_000.0)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u007")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u007")
        session.dispatchEventForTesting(
            .userTranscript("eta", isFinal: true, utteranceMetrics: nearField, itemID: "item_7"),
            telemetryUtteranceID: "u007"
        )

        // Advance +16.0s of silence (>15.0s default window) so ALL prior fragments expire cleanly.
        clock.advance(ms: 16_000.0)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u008")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u008")
        session.dispatchEventForTesting(
            .userTranscript("theta", isFinal: true, utteranceMetrics: nearField, itemID: "item_8"),
            telemetryUtteranceID: "u008"
        )

        logger.flush()

        let records = try readRecords(from: eventsURL)
        let turnStarts = records.filter { ($0["name"] as? String) == "turn.start" }
        XCTAssertEqual(turnStarts.count, 8)

        // Turn 6: max 4 earlier fragments (beta, gamma, delta, epsilon) + latest (zeta); alpha/u001 pruned!
        let t6 = turnStarts[5]
        let t6Prompt = try XCTUnwrap(t6["prompt"] as? String)
        XCTAssertFalse(t6Prompt.contains("alpha"), "alpha must be pruned at maxFragments == 4")
        XCTAssertTrue(t6Prompt.contains("beta | gamma | delta | epsilon"))
        XCTAssertTrue(t6Prompt.contains("zeta"))
        XCTAssertEqual(t6["utterance_ids"] as? [String], ["u002", "u003", "u004", "u005", "u006"])

        // Turn 7: within 15s window, capacity cap (4) retains gamma..zeta + eta in exact lockstep!
        let t7 = turnStarts[6]
        let t7Prompt = try XCTUnwrap(t7["prompt"] as? String)
        XCTAssertFalse(t7Prompt.contains("beta"))
        XCTAssertTrue(t7Prompt.contains("gamma | delta | epsilon | zeta"))
        XCTAssertTrue(t7Prompt.contains("eta"))
        XCTAssertEqual(t7["utterance_ids"] as? [String], ["u003", "u004", "u005", "u006", "u007"])

        // Turn 8: all earlier fragments expired (>15s silence); only theta/u008 remains!
        let t8 = turnStarts[7]
        XCTAssertEqual(t8["prompt"] as? String, "theta")
        XCTAssertEqual(t8["utterance_ids"] as? [String], ["u008"])

        session.interrupt(playCue: false)
    }

    // MARK: - 8. P1-4: Speculative completion cancelled/muted BEFORE adoption never pollutes next unrelated Turn usage

    @MainActor
    func testDiscardedSpeculativeCompletionNeverPollutesNextUnrelatedTurnUsage() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-speculative-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let cfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
        ])
        let logger = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        actor SpecUsageSSEScript {
            private(set) var callCount = 0

            func nextResponse() -> ResponsesHTTPStreamResponse {
                callCount += 1
                let idx = callCount
                let (rid, inputTokens, outputTokens) = idx == 1
                    ? ("resp_spec_discarded", 9999, 77)
                    : ("resp_real_turn_1", 1234, 15)
                let sse =
                    "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(rid)\"}}\n\n" +
                    "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
                    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(rid)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":\(inputTokens),\"output_tokens\":\(outputTokens),\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
                    "data: [DONE]\n\n"
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        }

        let script = SpecUsageSSEScript()
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "lineage-spec-usage",
            telemetry: logger,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { _ in
                await script.nextResponse()
            }
        )
        let proxy = LineagePromoteGateTransport(inner: responsesClient)
        let frame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594)
        let state = AppState()
        state.isVoiceActive = true
        state.phase = .listening

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: proxy,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 901) },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            func get() -> Bool { lock.withLock { value } }
        }
        let promotePaused = FlagBox()
        await proxy.setOnPromotePaused { promotePaused.set() }

        // 1) Trigger speculative inference that completes BEFORE Final arrives (usage = 9999 / 77).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.userTranscript("open safari", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")

        let specRequested = await waitUntil { await script.callCount == 1 }
        XCTAssertTrue(specRequested)
        // Give the pre-completed SSE stream a moment to buffer its response.completed + usage on SpeculativeEntry.
        try? await Task.sleep(nanoseconds: 60_000_000)

        // 2) Deliver matching Final -> enters promoteSpeculativeResponse and pauses inside proxy.
        session.dispatchEventForTesting(.userTranscript("open safari", isFinal: true), telemetryUtteranceID: "u001")
        let reachedPromotePause = await waitUntil { promotePaused.get() }
        XCTAssertTrue(reachedPromotePause)

        // 3) Mute BEFORE adoption, then release promote so DesktopSession hits its cancel/mute adoption guard!
        session.toggleMute()
        await proxy.releasePromote()
        try? await Task.sleep(nanoseconds: 60_000_000)

        // 4) Unmute and submit an unrelated formal Turn 1 (usage = 1234 / 15).
        session.toggleMute()
        session.submitTextPrompt("unrelated formal turn")
        let turn1Completed = await waitUntil(timeoutSeconds: 4.0) {
            let calls = await script.callCount
            return calls == 2 && !session.isCommandRunnerActive && state.phase == .listening
        }
        XCTAssertTrue(turn1Completed)
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let usageEvents = records.filter { ($0["name"] as? String) == "responses.usage" }

        // Discarded speculative usage must NEVER be stamped onto turn 1 / t001-r01!
        let discardedSpecUsage = try XCTUnwrap(usageEvents.first { ($0["input_tokens"] as? Int) == 9999 })
        XCTAssertEqual(discardedSpecUsage["turn"] as? Int, 0, "Discarded speculative usage must never attach to turn 1")
        XCTAssertEqual(discardedSpecUsage["speculative"] as? Bool, true)
        XCTAssertEqual(discardedSpecUsage["promoted"] as? Bool, false)
        XCTAssertNil(discardedSpecUsage["call_id"], "Unpromoted speculative usage must not claim a turn call_id")

        // Formal Turn 1 must have ONLY its own fresh usage (1234 / 15) bound to (turn: 1, round: 1, call_id: t001-r01)!
        let turn1Usages = usageEvents.filter { ($0["turn"] as? Int) == 1 }
        XCTAssertEqual(turn1Usages.count, 1, "Unrelated Turn 1 must receive strictly its own single usage record")
        XCTAssertEqual(turn1Usages[0]["input_tokens"] as? Int, 1234)
        XCTAssertEqual(turn1Usages[0]["output_tokens"] as? Int, 15)
        XCTAssertEqual(turn1Usages[0]["round"] as? Int, 1)
        XCTAssertEqual(turn1Usages[0]["call_id"] as? String, "t001-r01")

        session.interrupt(playCue: false)
    }

    // MARK: - 9. P1-5: Suspended syncPictureGeometry preempted by new Turn never saves screenshot or allocates Round #1 on new Turn

    @MainActor
    func testSuspendedSyncPictureGeometryPreemptedByNewTurnNeverSavesScreenshotOrAllocatesRoundOnNewTurn() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-sync-preempt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true,
            eventsFileURL: eventsURL
        )

        actor PreemptableGeometryTransport: RealtimeTransport {
            private var handler: (@Sendable (RealtimeEvent, UInt64?, String?) -> Void)?
            private(set) var syncCallCount = 0
            private(set) var sentUserMessages: [String] = []
            private var firstSyncContinuation: CheckedContinuation<Int?, Never>?
            private var onFirstSyncEntered: (@Sendable () -> Void)?

            func setOnFirstSyncEntered(_ cb: @escaping @Sendable () -> Void) {
                self.onFirstSyncEntered = cb
            }

            func resumeFirstSync() {
                firstSyncContinuation?.resume(returning: 8000)
                firstSyncContinuation = nil
            }

            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
                self.handler = { event, _, _ in handler(event) }
            }
            func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
                self.handler = { event, gen, _ in handler(event, gen) }
            }
            func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async {
                self.handler = handler
            }
            func connect() async throws {}
            func disconnect() async {}
            func connected() async -> Bool { true }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}

            func syncPictureGeometry(
                pictureWidth: Int,
                pictureHeight: Int,
                displayPointsPerPixel: Double,
                cursorSpeedPreset: CursorSpeedPreset
            ) async -> Int? {
                syncCallCount += 1
                if syncCallCount == 1 {
                    return await withCheckedContinuation { (cont: CheckedContinuation<Int?, Never>) in
                        self.firstSyncContinuation = cont
                        self.onFirstSyncEntered?()
                    }
                }
                return 8000
            }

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
                sentUserMessages.append(text)
                guard triggerResponse else { return }
                let cb = handler
                Task {
                    cb?(.responseCreated, responseGeneration, nil)
                    cb?(.assistantTextDelta("stop\n"), responseGeneration, nil)
                    cb?(.responseDone, responseGeneration, nil)
                }
            }
        }

        let staleFrame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594, red: 0.9, green: 0.1, blue: 0.1)
        let freshFrame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594, red: 0.1, green: 0.2, blue: 0.9)
        XCTAssertNotEqual(staleFrame.jpegData, freshFrame.jpegData)

        final class CaptureController: @unchecked Sendable {
            private let lock = NSLock()
            private var call = 0
            private var secondCaptureGate: CheckedContinuation<Void, Never>?
            private var secondCaptureWaiting = false

            func nextIndex() -> Int {
                lock.withLock {
                    call += 1
                    return call
                }
            }

            func waitForSecondCaptureRelease() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    lock.withLock {
                        secondCaptureGate = cont
                        secondCaptureWaiting = true
                    }
                }
            }

            func isSecondCaptureWaiting() -> Bool {
                lock.withLock { secondCaptureWaiting }
            }

            func releaseSecondCapture() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    let c = secondCaptureGate
                    secondCaptureGate = nil
                    return c
                }
                cont?.resume()
            }
        }

        final class SyncFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            func mark() { lock.withLock { entered = true } }
            func isMarked() -> Bool { lock.withLock { entered } }
        }

        let captureCtrl = CaptureController()
        let syncFlag = SyncFlag()
        let transport = PreemptableGeometryTransport()
        await transport.setOnFirstSyncEntered { syncFlag.mark() }

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    let idx = captureCtrl.nextIndex()
                    if idx == 1 {
                        return staleFrame
                    }
                    await captureCtrl.waitForSecondCaptureRelease()
                    return freshFrame
                },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()

        // 1) Start Turn 1 and wait until it suspends inside `syncTransportPictureGeometryIfNeeded`.
        session.submitTextPrompt("Turn 1 stale")
        let enteredSync1 = await waitUntil { syncFlag.isMarked() }
        XCTAssertTrue(enteredSync1)

        // 2) Preempt with Turn 2 (bumps turnEpoch & telemetry.currentTurn -> 2) and hold Turn 2 in captureFrame.
        session.submitTextPrompt("Turn 2 fresh")
        let turn2WaitingCapture = await waitUntil { captureCtrl.isSecondCaptureWaiting() }
        XCTAssertTrue(turn2WaitingCapture)

        // 3) Resume stale Turn 1's `syncPictureGeometry` BEFORE Turn 2 saves its screenshot or calls `beginLLMRound()`!
        await transport.resumeFirstSync()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // 4) Now let Turn 2 finish cleanly.
        captureCtrl.releaseSecondCapture()
        let turn2Done = await waitUntil(timeoutSeconds: 4.0) {
            let sent = await transport.sentUserMessages.count
            return sent == 1 && !session.isCommandRunnerActive && state.phase == .idle
        }
        XCTAssertTrue(turn2Done)
        logger.flush()

        let sent = await transport.sentUserMessages
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].contains("Turn 2 fresh"), "Stale Turn 1 must never send a user request after preemption")

        let records = try readRecords(from: eventsURL)
        let turnInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        }
        XCTAssertEqual(turnInputs.count, 1, "Stale Turn 1 must not emit a turn.input or allocate a round on Turn 2")
        XCTAssertEqual(turnInputs[0]["turn"] as? Int, 2)
        XCTAssertEqual(turnInputs[0]["round"] as? Int, 1)
        XCTAssertEqual(turnInputs[0]["call_id"] as? String, "t002-r01")
        let shotName = try XCTUnwrap(turnInputs[0]["screenshot"] as? String)
        XCTAssertEqual(shotName, "t002-s000-input.jpg")

        let framesDir = try XCTUnwrap(logger.framesDirURL)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: framesDir.path)
        XCTAssertEqual(savedFiles, ["t002-s000-input.jpg"], "Stale Turn 1 must NOT save a screenshot onto Turn 2")
        let savedBytes = try Data(contentsOf: framesDir.appendingPathComponent("t002-s000-input.jpg"))
        XCTAssertEqual(savedBytes, freshFrame.jpegData, "Saved screenshot must belong strictly to Turn 2, not stale Turn 1")

        session.interrupt(playCue: false)
    }

    // MARK: - 10. P1-6 + P2-2: Consecutive 0-tool parse-error continuations keep distinct JPEG files & protocol.ab_timing call_id

    @MainActor
    func testConsecutiveZeroToolParseErrorContinuationsPreserveDistinctScreenshotFilesAndProtocolTimingCallIDs() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-zero-tool-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true,
            eventsFileURL: eventsURL
        )

        let frame1 = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594, red: 0.85, green: 0.15, blue: 0.15)
        let frame2 = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594, red: 0.15, green: 0.85, blue: 0.15)
        let frame3 = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594, red: 0.15, green: 0.15, blue: 0.85)
        XCTAssertNotEqual(frame2.jpegData, frame3.jpegData)

        final class FrameSequence: @unchecked Sendable {
            private let lock = NSLock()
            private let frames: [CapturedFrame]
            private var index = 0
            init(_ frames: [CapturedFrame]) { self.frames = frames }
            func next() -> CapturedFrame {
                lock.withLock {
                    let chosen = frames[min(index, frames.count - 1)]
                    index += 1
                    return chosen
                }
            }
        }

        let seq = FrameSequence([frame1, frame2, frame3])
        let transport = LineageMockRealtimeTransport()
        // Round 1 & Round 2 both fail syntax parsing with ZERO executed tools (stepCount == 0),
        // triggering two consecutive 0-tool continuation rounds before Round 3 finishes with `stop`.
        await transport.setScriptedRounds([
            ["click bad_coords\n"],
            ["move invalid_xy\n"],
            ["stop\n"],
        ])

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in seq.next() },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()

        session.submitTextPrompt("Retry after two parse errors")
        let finished = await waitUntil(timeoutSeconds: 4.0) {
            let sent = await transport.sentUserMessages.count
            return sent == 3 && !session.isCommandRunnerActive && state.phase == .idle
        }
        XCTAssertTrue(finished, "Expected 3-round turn (2 zero-tool parse-error continuations + stop) to finish")
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let framesDir = try XCTUnwrap(logger.framesDirURL)

        let contInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "continuation.input"
        }
        XCTAssertEqual(contInputs.count, 2)
        XCTAssertEqual(contInputs[0]["round"] as? Int, 2)
        XCTAssertEqual(contInputs[0]["call_id"] as? String, "t001-r02")
        XCTAssertEqual(contInputs[1]["round"] as? Int, 3)
        XCTAssertEqual(contInputs[1]["call_id"] as? String, "t001-r03")

        let shot2 = try XCTUnwrap(contInputs[0]["screenshot"] as? String)
        let shot3 = try XCTUnwrap(contInputs[1]["screenshot"] as? String)
        XCTAssertEqual(shot2, "t001-r02-s000-continuation.jpg")
        XCTAssertEqual(shot3, "t001-r03-s000-continuation.jpg")
        XCTAssertNotEqual(shot2, shot3, "Consecutive 0-tool continuation rounds must produce distinct screenshot filenames")

        let url2 = framesDir.appendingPathComponent(shot2)
        let url3 = framesDir.appendingPathComponent(shot3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path))
        XCTAssertEqual(try Data(contentsOf: url2), frame2.jpegData, "Round 2 continuation JPEG must survive intact on disk")
        XCTAssertEqual(try Data(contentsOf: url3), frame3.jpegData, "Round 3 continuation JPEG must survive intact on disk")

        // Verify P2-2: protocol.ab_timing carries round & call_id across all continuation rounds.
        let firstTokenTimings = records.filter {
            ($0["name"] as? String) == "protocol.ab_timing" && ($0["stage"] as? String) == "first_token"
        }
        XCTAssertEqual(firstTokenTimings.compactMap { $0["call_id"] as? String }, ["t001-r01", "t001-r02", "t001-r03"])
        XCTAssertEqual(firstTokenTimings.compactMap { $0["round"] as? Int }, [1, 2, 3])

        let dispatchTimings = records.filter {
            ($0["name"] as? String) == "protocol.ab_timing" && ($0["stage"] as? String) == "first_command_dispatch"
        }
        XCTAssertEqual(dispatchTimings.compactMap { $0["call_id"] as? String }, ["t001-r03"])

        session.interrupt(playCue: false)
    }

    // MARK: - 11. P1-4 (Round-2 residual): In-flight promoted SSE completing before DesktopSession adoption binds exact Turn & call_id

    @MainActor
    func testInFlightPromotedSpeculativeCompletionBeforeAdoptionBindsExactTurnAndCallID() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lineage-inflight-spec-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let cfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
        ])
        let logger = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        actor InFlightSpecStreamController {
            private(set) var callCount = 0
            private var heldStreams: [Int: AsyncThrowingStream<Data, Error>.Continuation] = [:]

            func openResponse() -> ResponsesHTTPStreamResponse {
                callCount += 1
                let idx = callCount
                if idx == 1 {
                    // Turn 1: regular formal turn completes immediately (1111 / 11).
                    let sse =
                        "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_t1\"}}\n\n" +
                        "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
                        "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_t1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1111,\"output_tokens\":11,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
                        "data: [DONE]\n\n"
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                }

                // Call 2 (adopted in-flight) & Call 3 (aborted in-flight): stay OPEN after response.created + delta.
                var captured: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    captured = cont
                }
                heldStreams[idx] = captured
                let rid = idx == 2 ? "resp_spec_inflight_adopt" : "resp_spec_inflight_abort"
                let opening =
                    "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(rid)\"}}\n\n" +
                    "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n"
                captured.yield(Data(opening.utf8))
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }

            func completeHeld(callIndex: Int, responseID: String, inputTokens: Int, outputTokens: Int) {
                guard let cont = heldStreams.removeValue(forKey: callIndex) else { return }
                let tail =
                    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":\(inputTokens),\"output_tokens\":\(outputTokens),\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
                    "data: [DONE]\n\n"
                cont.yield(Data(tail.utf8))
                cont.finish()
            }
        }

        final class CounterFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            func value() -> Int { lock.withLock { count } }
        }

        let ctrl = InFlightSpecStreamController()
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "lineage-inflight-spec",
            telemetry: logger,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { _ in
                await ctrl.openResponse()
            }
        )
        let proxy = LineagePromoteGateTransport(inner: responsesClient)
        let pauseCounter = CounterFlag()
        await proxy.setOnPromotePaused { pauseCounter.increment() }

        let frame = try makeTestFrame(pictureW: 1056, pictureH: 594, encodedH: 594)
        let state = AppState()
        state.isVoiceActive = true
        state.phase = .listening

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: proxy,
            audio: AudioCaptureEngine(),
            telemetry: logger,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 902) },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()

        // 1) Run formal Turn 1 so telemetry.currentTurn == 1 (stale turn that an unbuffered race would pollute).
        session.submitTextPrompt("First formal turn")
        let turn1Done = await waitUntil(timeoutSeconds: 4.0) {
            let calls = await ctrl.callCount
            return calls == 1 && !session.isCommandRunnerActive && state.phase == .listening
        }
        XCTAssertTrue(turn1Done)

        // 2) Launch in-flight speculative request (Call 2) and deliver matching Final -> pauses inside proxy AFTER promote returns in-flight!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.userTranscript("open notes", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")
        let spec2Launched = await waitUntil { await ctrl.callCount == 2 }
        XCTAssertTrue(spec2Launched)
        try? await Task.sleep(nanoseconds: 40_000_000)

        session.dispatchEventForTesting(.userTranscript("open notes", isFinal: true), telemetryUtteranceID: "u001")
        let pausedForAdopt = await waitUntil { pauseCounter.value() == 1 }
        XCTAssertTrue(pausedForAdopt)

        // 3) Fire SSE `response.completed` (2222 / 22) WHILE DesktopSession has NOT yet called newTurn / beginLLMRound!
        await ctrl.completeHeld(callIndex: 2, responseID: "resp_spec_inflight_adopt", inputTokens: 2222, outputTokens: 22)
        let serverDone2 = await waitUntil {
            await responsesClient.currentServerResponseID() == "resp_spec_inflight_adopt"
        }
        XCTAssertTrue(serverDone2, "In-flight SSE response.completed must finish before DesktopSession adopts")

        // Verify usage is buffered and NOT prematurely logged onto stale Turn 1.
        logger.flush()
        let midRecords = try readRecords(from: eventsURL)
        let midUsages = midRecords.filter { ($0["name"] as? String) == "responses.usage" }
        XCTAssertEqual(midUsages.count, 1, "Buffered in-flight promoted usage must NOT log onto stale Turn 1 before adoption")

        // 4) Release promote -> DesktopSession adopts Turn 2 and flushes buffered usage bound strictly to (turn: 2, call_id: t002-r01)!
        await proxy.releasePromote()
        let turn2Done = await waitUntil(timeoutSeconds: 4.0) {
            logger.currentTurn == 2 && !session.isCommandRunnerActive && state.phase == .listening
        }
        XCTAssertTrue(turn2Done)

        // 5) Bonus: verify in-flight promoted completion aborted by mute before adoption flushes cleanly as unpromoted (turn: 0).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("open calendar", isFinal: false), telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")
        let spec3Launched = await waitUntil { await ctrl.callCount == 3 }
        XCTAssertTrue(spec3Launched)
        try? await Task.sleep(nanoseconds: 40_000_000)

        session.dispatchEventForTesting(.userTranscript("open calendar", isFinal: true), telemetryUtteranceID: "u002")
        let pausedForAbort = await waitUntil { pauseCounter.value() == 2 }
        XCTAssertTrue(pausedForAbort)

        await ctrl.completeHeld(callIndex: 3, responseID: "resp_spec_inflight_abort", inputTokens: 3333, outputTokens: 33)
        let serverDone3 = await waitUntil {
            await responsesClient.currentServerResponseID() == "resp_spec_inflight_abort"
        }
        XCTAssertTrue(serverDone3)

        session.toggleMute()
        await proxy.releasePromote()
        try? await Task.sleep(nanoseconds: 60_000_000)
        logger.flush()

        let records = try readRecords(from: eventsURL)
        let usageEvents = records.filter { ($0["name"] as? String) == "responses.usage" }

        // Turn 1: still ONLY its own 1111/11 usage.
        let t1Usages = usageEvents.filter { ($0["turn"] as? Int) == 1 }
        XCTAssertEqual(t1Usages.count, 1)
        XCTAssertEqual(t1Usages[0]["input_tokens"] as? Int, 1111)
        XCTAssertEqual(t1Usages[0]["call_id"] as? String, "t001-r01")

        // Turn 2: adopted in-flight promoted usage (2222/22) logged EXACTLY ONCE with turn: 2, round: 1, call_id: t002-r01!
        let adoptUsages = usageEvents.filter { ($0["input_tokens"] as? Int) == 2222 }
        XCTAssertEqual(adoptUsages.count, 1, "Adopted in-flight promoted usage must be logged exactly once")
        XCTAssertEqual(adoptUsages[0]["turn"] as? Int, 2)
        XCTAssertEqual(adoptUsages[0]["round"] as? Int, 1)
        XCTAssertEqual(adoptUsages[0]["call_id"] as? String, "t002-r01")
        XCTAssertEqual(adoptUsages[0]["output_tokens"] as? Int, 22)
        XCTAssertEqual(adoptUsages[0]["speculative"] as? Bool, true)
        XCTAssertEqual(adoptUsages[0]["promoted"] as? Bool, true)

        // Aborted in-flight promoted usage (3333/33): logged EXACTLY ONCE as unpromoted turn: 0, never polluting Turn 2!
        let abortUsages = usageEvents.filter { ($0["input_tokens"] as? Int) == 3333 }
        XCTAssertEqual(abortUsages.count, 1, "Aborted in-flight promoted usage must be logged exactly once as unpromoted")
        XCTAssertEqual(abortUsages[0]["turn"] as? Int, 0)
        XCTAssertNil(abortUsages[0]["call_id"])
        XCTAssertEqual(abortUsages[0]["speculative"] as? Bool, true)
        XCTAssertEqual(abortUsages[0]["promoted"] as? Bool, false)

        session.interrupt(playCue: false)
    }
}
