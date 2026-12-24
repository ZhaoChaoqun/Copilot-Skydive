import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Helpers

private final class Issue18StubSpeechDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "stub_silero_vad"
    private let lock = NSLock()
    private var probabilities: [Float?]
    private(set) var evaluateCount = 0

    init(probabilities: [Float?]) {
        self.probabilities = probabilities
    }

    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.lock()
        defer { lock.unlock() }
        evaluateCount += 1
        guard !probabilities.isEmpty else {
            return SpeechActivityEvaluation(probability: 0.0, isSpeech: false, inferenceMs: 0.2, detectorName: name)
        }
        guard let prob = probabilities.removeFirst() else {
            return nil
        }
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(
            probability: prob,
            isSpeech: prob >= threshold,
            inferenceMs: 0.2,
            detectorName: name
        )
    }

    func reset() {}
}

private struct Issue18StubTurnPredictor: AcousticTurnPredictor {
    let probability: Double
    let inferenceMs: Double

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        probability
    }

    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        AcousticTurnPrediction(probability: probability, inferenceMs: inferenceMs)
    }
}

private final class Issue18EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [AzureTranscriptionEvent] = []
    private var storedOutbound: [String] = []

    func recordEvent(_ event: AzureTranscriptionEvent) {
        lock.lock()
        storedEvents.append(event)
        lock.unlock()
    }

    func recordOutbound(_ raw: String) {
        lock.lock()
        storedOutbound.append(raw)
        lock.unlock()
    }

    var events: [AzureTranscriptionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    var outboundTypes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedOutbound.compactMap { raw in
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                return nil
            }
            return type
        }
    }
}

private actor Issue18MockRealtimeTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var sentTurns: [String] = []
    private(set) var cancelResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTurns.append(text)
    }

    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
        sentTurns.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}

    func cancelResponse() async {
        cancelResponseCount += 1
    }
}

// MARK: - Tests

final class Issue18FarFieldVoiceGuardTests: XCTestCase {

    /// Generates a deterministic 40ms 24kHz mono PCM16 sine wave with the exact requested linear RMS.
    /// For a pure sine wave, `peak = rms * sqrt(2)`.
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

    private func makeSyntheticFrame() throws -> CapturedFrame {
        let width = 320
        let height = 180
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "Issue18Tests", code: 1)
        }
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1440,
            screenHeight: 900,
            imageWidth: width,
            imageHeight: height
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [120],
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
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

    @MainActor
    private func waitUntil(timeoutSeconds: Double = 2.0, condition: @escaping @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Far-Field Coworker Speech Rejected Before ASR Commit

    func testFarFieldCoworkerSpeechAboveMacMicFloorIsRejectedBeforeASRCommitAndLogsTelemetry() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue18-farfield-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        XCTAssertEqual(cfg.vadMinUtterancePeakRMS, 0.015, accuracy: 1e-6)
        XCTAssertEqual(cfg.vadActiveTurnMinPeakRMS, 0.030, accuracy: 1e-6)

        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
        let collector = Issue18EventCollector()

        // Mac mic floor (~0.002) bypasses Silero pre-gate (0.004), so stub only receives coworker + trailing frames.
        // 5 frames (200ms) of far-field coworker speech (rms = 0.008 < 0.015) + 5 frames (200ms) of trailing room floor.
        var probs: [Float?] = Array(repeating: 0.88, count: 5)
        probs.append(contentsOf: Array(repeating: 0.05, count: 5))
        let detector = Issue18StubSpeechDetector(probabilities: probs)

        var vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 200,
            preRollChunks: 2,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: 0.004,
            minUtterancePeakRMS: cfg.vadMinUtterancePeakRMS
        )
        XCTAssertEqual(vadCfg.minUtterancePeakRMS, 0.015, accuracy: 1e-6)
        vadCfg.smartTurnProbeSilenceMs = 200

        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .maiTranscribe2Streaming,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { collector.recordOutbound($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: detector,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        await client.setEventHandler { collector.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let macMicFloor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)
        let farFieldCoworker = makeSinePCM16(durationMs: 40, targetRMS: 0.008)

        // Verify realistic RMS calibration of synthetic signals.
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: macMicFloor).rms, 0.002, accuracy: 0.0005)
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: farFieldCoworker).rms, 0.008, accuracy: 0.0005)

        // 3 frames of idle Mac mic floor (bypass Silero completely via RMS pre-gate).
        for _ in 0..<3 {
            await client.appendAudioPCM16(macMicFloor)
        }
        XCTAssertEqual(detector.evaluateCount, 0)

        // 5 frames (200ms) of far-field coworker speech + 5 frames (200ms) trailing room floor.
        for _ in 0..<5 {
            await client.appendAudioPCM16(farFieldCoworker)
        }
        for _ in 0..<5 {
            await client.appendAudioPCM16(macMicFloor)
        }

        // Must send `input_audio_buffer.clear`, NEVER `input_audio_buffer.commit`, and NEVER emit `.speechStopped`.
        let types = collector.outboundTypes
        XCTAssertFalse(types.contains("input_audio_buffer.commit"), "Far-field speech below minUtterancePeakRMS must NEVER commit to ASR")
        XCTAssertTrue(types.contains("input_audio_buffer.clear"), "Far-field speech must clear uncommitted buffer cleanly")
        XCTAssertEqual(collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count, 0)

        // Telemetry must record `vad.far_field_rejected` with accurate acoustic fields.
        let records = try readTelemetryRecords(in: tmpDir)
        let rejected = records.filter { ($0["name"] as? String) == "vad.far_field_rejected" }
        XCTAssertEqual(rejected.count, 1)
        let event = try XCTUnwrap(rejected.first)
        XCTAssertEqual(try XCTUnwrap(event["peak_rms"] as? Double), 0.008, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(event["mean_rms"] as? Double), 0.008, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(event["duration_ms"] as? Double), 200.0, accuracy: 1.0)
        XCTAssertEqual(try XCTUnwrap(event["min_peak_rms"] as? Double), 0.015, accuracy: 0.0005)
    }

    func testFarFieldGateCanBeDisabledBySettingMinUtterancePeakRMSToZero() {
        var probs: [Float?] = Array(repeating: 0.90, count: 4)
        probs.append(contentsOf: Array(repeating: 0.05, count: 5))
        let detector = Issue18StubSpeechDetector(probabilities: probs)

        let cfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 200,
            preRollChunks: 0,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: 0.004,
            minUtterancePeakRMS: 0.0
        )
        let vad = HybridVoiceActivityDetector(configuration: cfg, speechDetector: detector)

        let quietSpeech = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
        let floor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        for _ in 0..<4 { _ = vad.process(quietSpeech) }
        var endDecision: HybridVoiceActivityDetector.Decision?
        for _ in 0..<5 {
            let d = vad.process(floor)
            if d.didEndSpeech { endDecision = d }
        }
        XCTAssertEqual(endDecision?.shouldCommit, true, "Setting minUtterancePeakRMS to 0 must disable the far-field gate")
        XCTAssertEqual(endDecision?.rejectedAsFarField, false)
    }

    // MARK: - 2. Near-Field Speech & Single-Syllable Commands Commit with Accurate Metrics

    func testNearFieldSingleSyllableCommandsCommitReliablyWithAccurateUtteranceMetrics() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue18-nearfield-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
        let collector = Issue18EventCollector()

        // Simulate a crisp 120ms single-syllable command ("上"/"下"/"左"/"右") across 3 frames
        // with varying near-field RMS [0.04, 0.06, 0.05] followed by 200ms trailing silence.
        var probs: [Float?] = [0.92, 0.95, 0.89]
        probs.append(contentsOf: Array(repeating: 0.04, count: 5))
        let detector = Issue18StubSpeechDetector(probabilities: probs)
        let predictor = Issue18StubTurnPredictor(probability: 0.94, inferenceMs: 12.5)

        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 600,
            preRollChunks: 2,
            smartTurnProbeSilenceMs: 200,
            smartTurnThreshold: 0.50,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .maiTranscribe2Streaming,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { collector.recordOutbound($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: detector,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        await client.setEventHandler { collector.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let floor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)
        await client.appendAudioPCM16(floor)
        await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.04))
        await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.06))
        await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.05))
        for _ in 0..<5 {
            await client.appendAudioPCM16(floor)
        }

        XCTAssertTrue(collector.outboundTypes.contains("input_audio_buffer.commit"))
        let stoppedEvent = collector.events.first {
            if case .speechStopped = $0 { return true }
            return false
        }
        guard case .speechStopped(let latencyMs, let metrics) = stoppedEvent else {
            return XCTFail("Expected .speechStopped with latency & metrics")
        }
        XCTAssertEqual(try XCTUnwrap(latencyMs), 212.5, accuracy: 0.5)
        let unwrappedMetrics = try XCTUnwrap(metrics)
        XCTAssertEqual(unwrappedMetrics.frameCount, 3)
        XCTAssertEqual(unwrappedMetrics.speechDurationMs, 120.0, accuracy: 0.5)
        XCTAssertEqual(unwrappedMetrics.peakRMS, 0.06, accuracy: 0.001)
        XCTAssertEqual(unwrappedMetrics.meanRMS, 0.05, accuracy: 0.001)

        // Verify `vad.utterance_metrics` telemetry is logged for empirical threshold calibration.
        let records = try readTelemetryRecords(in: tmpDir)
        let metricEvents = records.filter { ($0["name"] as? String) == "vad.utterance_metrics" }
        XCTAssertEqual(metricEvents.count, 1)
        let metricEvent = try XCTUnwrap(metricEvents.first)
        XCTAssertEqual(try XCTUnwrap(metricEvent["peak_rms"] as? Double), 0.06, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metricEvent["mean_rms"] as? Double), 0.05, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metricEvent["duration_ms"] as? Double), 120.0, accuracy: 1.0)
    }

    // MARK: - 3. ActiveTurnBargeInGuard Pure Logic & DesktopSession Active-Turn Wiring

    func testActiveTurnBargeInGuardRejects9ec7df4dChatterAndAllowsNearFieldCommands() {
        let guardPolicy = ActiveTurnBargeInGuard(
            minUtterancePeakRMS: 0.015,
            activeTurnMinPeakRMS: 0.030
        )

        let lowEnergyCoworker = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.016, speechDurationMs: 600, frameCount: 15)
        let farFieldGhost = SpeechUtteranceMetrics(peakRMS: 0.009, meanRMS: 0.007, speechDurationMs: 120, frameCount: 3)
        let nearFieldUser = SpeechUtteranceMetrics(peakRMS: 0.065, meanRMS: 0.048, speechDurationMs: 280, frameCount: 7)
        let softControlUser = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.016, speechDurationMs: 160, frameCount: 4)

        // 9ec7df4d-style background chatter & fillers must be rejected even at near-field RMS or nil metrics:
        for filler in ["因为因为", "讲。", "是的，然后。", "嗯", "好的", "就是", "那个", "um", "yeah, okay", "hmm..."] {
            XCTAssertFalse(
                guardPolicy.evaluate(transcript: filler, utteranceMetrics: nearFieldUser).shouldAllow,
                "Filler '\(filler)' must be ignored during active turn"
            )
            XCTAssertFalse(
                guardPolicy.evaluate(transcript: filler, utteranceMetrics: nil).shouldAllow,
                "Filler '\(filler)' must be ignored even when metrics are nil (server VAD)"
            )
        }

        // Low-RMS coworker sentences from trace 9ec7df4d must be rejected by activeTurnMinPeakRMS (0.030):
        for coworkerSentence in [
            "a.com redirect 到 b.com 。",
            "b.com boots at office 。",
            "对那如果我们每一跳都查",
            "对，那这是期待的行为就是得让他把它加到白名单里。"
        ] {
            let decision = guardPolicy.evaluate(transcript: coworkerSentence, utteranceMetrics: lowEnergyCoworker)
            XCTAssertEqual(decision, .ignore(reason: "low_energy_during_active_turn"))
        }

        // Explicit control commands & crisp single-character directional commands must be allowed:
        for cmd in ["停止", "停", "取消", "别动", "算了", "等一下", "等等", "暂停", "换", "快点", "慢点", "stop", "Cancel!", "wait", "pause", "abort", "faster", "slower"] {
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: nearFieldUser),
                .allow(reason: "explicit_control_command"),
                "Explicit control command '\(cmd)' must interrupt immediately"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: softControlUser),
                .allow(reason: "explicit_control_command"),
                "Explicit control command '\(cmd)' at >= minUtterancePeakRMS must still interrupt"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: farFieldGhost),
                .ignore(reason: "far_field_ghost"),
                "Far-field ghost '\(cmd)' below minUtterancePeakRMS must be rejected"
            )
        }

        for dir in ["上", "下", "左", "右", "上。", "up", "down", "left", "right"] {
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: nearFieldUser),
                .allow(reason: "directional_command"),
                "Directional command '\(dir)' must interrupt immediately"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: softControlUser),
                .allow(reason: "directional_command"),
                "Directional command '\(dir)' at >= minUtterancePeakRMS must interrupt"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: farFieldGhost),
                .ignore(reason: "far_field_ghost")
            )
        }

        // Near-field substantive redirect interrupts immediately:
        XCTAssertEqual(
            guardPolicy.evaluate(transcript: "换一个方向", utteranceMetrics: nearFieldUser),
            .allow(reason: "substantive_near_field")
        )
    }

    @MainActor
    func testDesktopSessionIgnoresBackgroundChatterDuringActiveTurnAndAllowsIntentionalBargeIn() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue18-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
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

        // Start Turn 1 (real user request) -> hasActiveTurn == true, state.phase == .thinking.
        session.submitTextPrompt("帮我打开 teams ，然后给伊森赵发一条消息说晚上好。")
        let turn1Sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(turn1Sent)
        XCTAssertEqual(state.phase, .thinking)

        let lowEnergyCoworker = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.015, speechDurationMs: 500, frameCount: 12)
        let nearFieldUser = SpeechUtteranceMetrics(peakRMS: 0.065, meanRMS: 0.050, speechDurationMs: 160, frameCount: 4)

        // Background chatter arrives while Turn 1 is still active -> must NOT flip phase to .listening or interrupt!
        session.dispatchEventForTesting(.speechStarted)
        XCTAssertEqual(state.phase, .thinking, ".speechStarted during active turn must not clobber HUD working phase")
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("因为因为", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("讲。", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("是的，然后。", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("a.com redirect 到 b.com 。", isFinal: true, utteranceMetrics: lowEnergyCoworker))

        try? await Task.sleep(nanoseconds: 60_000_000)
        let turnsAfterChatter = await transport.sentTurns.count
        let cancelsAfterChatter = await transport.cancelResponseCount
        XCTAssertEqual(turnsAfterChatter, 1, "Background chatter & fillers must NOT interrupt or spawn new turns")
        XCTAssertEqual(cancelsAfterChatter, 0)
        XCTAssertEqual(state.phase, .thinking, "Active turn phase must remain intact after ignored barge-ins")

        // Verify telemetry recorded all 4 `voice.barge_in_ignored` events with reason, peak_rms, and text_preview.
        let records = try readTelemetryRecords(in: tmpDir)
        let ignoredEvents = records.filter { ($0["name"] as? String) == "voice.barge_in_ignored" }
        XCTAssertEqual(ignoredEvents.count, 4)
        XCTAssertEqual(ignoredEvents.last?["reason"] as? String, "low_energy_during_active_turn")
        XCTAssertEqual(try XCTUnwrap(ignoredEvents.last?["peak_rms"] as? Double), 0.02, accuracy: 0.001)
        XCTAssertEqual(ignoredEvents.last?["text_preview"] as? String, "a.com redirect 到 b.com 。")

        // Intentional near-field barge-in commands MUST interrupt immediately:
        session.dispatchEventForTesting(.userTranscript("停止", isFinal: true, utteranceMetrics: nearFieldUser))
        let turn2Sent = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(turn2Sent, "Near-field '停止' must interrupt active turn immediately")

        session.dispatchEventForTesting(.userTranscript("stop", isFinal: true, utteranceMetrics: nearFieldUser))
        let turn3Sent = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(turn3Sent, "Near-field 'stop' must interrupt active turn immediately")

        session.dispatchEventForTesting(.userTranscript("换一个方向", isFinal: true, utteranceMetrics: nearFieldUser))
        let turn4Sent = await waitUntil { await transport.sentTurns.count == 4 }
        XCTAssertTrue(turn4Sent, "Near-field '换一个方向' must interrupt active turn immediately")

        session.dispatchEventForTesting(.userTranscript("上", isFinal: true, utteranceMetrics: nearFieldUser))
        let turn5Sent = await waitUntil { await transport.sentTurns.count == 5 }
        XCTAssertTrue(turn5Sent, "Near-field crisp single-syllable '上' must interrupt active turn immediately")
    }

    // MARK: - 4. Idle State (hasActiveTurn == false) Always Proceeds Normally

    @MainActor
    func testIdleSessionAcceptsNormalVoiceTranscriptsWithoutBargeInFiltering() async throws {
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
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
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        // When idle (hasActiveTurn == false), even a brief confirmation like "好的" or moderate-RMS utterance proceeds normally.
        let moderateMetrics = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.016, speechDurationMs: 160, frameCount: 4)
        session.dispatchEventForTesting(.userTranscript("好的", isFinal: true, utteranceMetrics: moderateMetrics))
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent, "Idle session must not apply ActiveTurnBargeInGuard")
    }

    // MARK: - 5. Direct `.speechStopped` Payload (No Queue Drift) & `ClientEnergyVAD` Typealias Compatibility

    func testSpeechStoppedCarriesLatencyAndMetricsWithoutQueueDriftAndPreservesTypealiasAndEnvConfig() async throws {
        // 1. Typealias compatibility: ClientEnergyVAD IS HybridVoiceActivityDetector.
        XCTAssertTrue(ClientEnergyVAD.self == HybridVoiceActivityDetector.self)
        let aliased: ClientEnergyVAD = HybridVoiceActivityDetector(configuration: .default)
        let direct: HybridVoiceActivityDetector = aliased
        XCTAssertEqual(direct.configuration, ClientEnergyVAD.Configuration.default)

        // 2. EnvConfig defaults, clamping (0.0...0.5), and disabling with 0.
        let clampedHigh = EnvConfig(values: [
            "SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS": "2.5",
            "SKYDIVE_VAD_ACTIVE_TURN_MIN_PEAK_RMS": "0.9"
        ])
        XCTAssertEqual(clampedHigh.vadMinUtterancePeakRMS, 0.5, accuracy: 1e-6)
        XCTAssertEqual(clampedHigh.vadActiveTurnMinPeakRMS, 0.5, accuracy: 1e-6)

        let disabledEnv = EnvConfig(values: [
            "SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS": "0",
            "SKYDIVE_VAD_ACTIVE_TURN_MIN_PEAK_RMS": "-0.1"
        ])
        XCTAssertEqual(disabledEnv.vadMinUtterancePeakRMS, 0.0, accuracy: 1e-6)
        XCTAssertEqual(disabledEnv.vadActiveTurnMinPeakRMS, 0.0, accuracy: 1e-6)

        let customEnv = EnvConfig(values: [
            "SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS": "0.022",
            "SKYDIVE_VAD_ACTIVE_TURN_MIN_PEAK_RMS": "0.045"
        ])
        let transcriptionCfg = TerraVoiceDirectTransport.makeTranscriptionConfiguration(config: customEnv)
        XCTAssertEqual(transcriptionCfg.vadConfiguration.minUtterancePeakRMS, 0.022, accuracy: 1e-6)

        // 3. Multiple utterances without calling `consumeLastEndpointLatencyMs()` never drift:
        //    each `.speechStopped` carries its exact latency & metrics, and `consumeLastEndpointLatencyMs()`
        //    returns the LATEST value (atomic last-value storage, NOT a stale FIFO entry).
        let collector = Issue18EventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.03,
            speechStopThreshold: 0.015,
            silenceDurationMs: 120,
            minSpeechMs: 80,
            preRollChunks: 0,
            minOnsetFrames: 1,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .maiTranscribe2Streaming,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { collector.recordOutbound($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false
        )
        await client.setEventHandler { collector.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let silence40 = makeSinePCM16(durationMs: 40, targetRMS: 0.0)
        // Utterance 1: peakRMS = 0.05, ended by 3 x 40ms = 120ms silence
        for _ in 0..<3 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.05)) }
        for _ in 0..<3 { await client.appendAudioPCM16(silence40) }

        // Utterance 2 (without consuming latency from #1): peakRMS = 0.12, ended via flushTurnIfSpeaking (0ms trailing silence)
        for _ in 0..<3 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.12)) }
        try await client.flushTurnIfSpeaking()

        let stoppedEvents: [(Double?, SpeechUtteranceMetrics?)] = collector.events.compactMap { event in
            if case .speechStopped(let latencyMs, let metrics) = event {
                return (latencyMs, metrics)
            }
            return nil
        }
        XCTAssertEqual(stoppedEvents.count, 2)
        XCTAssertEqual(try XCTUnwrap(stoppedEvents[0].0), 120.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(stoppedEvents[0].1).peakRMS, 0.05, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(stoppedEvents[1].0), 0.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(stoppedEvents[1].1).peakRMS, 0.12, accuracy: 0.002)

        // Atomic last-value storage returns Utterance #2's latency (0.0ms), NOT stale Utterance #1 (120.0ms)!
        XCTAssertEqual(try XCTUnwrap(client.consumeLastEndpointLatencyMs()), 0.0, accuracy: 0.5)
        XCTAssertNil(client.consumeLastEndpointLatencyMs(), "Second consume must return nil")

        // 4. End-to-end threading through TerraVoiceDirectTransport -> RealtimeEvent.userTranscript carries exact metrics.
        final class BridgedEventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [RealtimeEvent] = []
            func append(_ event: RealtimeEvent) {
                lock.lock()
                items.append(event)
                lock.unlock()
            }
            var last: RealtimeEvent? {
                lock.lock()
                defer { lock.unlock() }
                return items.last
            }
        }
        let bridgedBox = BridgedEventBox()
        let responsesClient = TerraResponsesClient(config: cfg, model: "gpt-6.1-terra")
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            transcriptionClient: client,
            responsesClient: responsesClient
        )
        let gotFinal = expectation(description: "Received final userTranscript with metrics")
        await transport.setEventHandler { event in
            bridgedBox.append(event)
            if case .userTranscript(_, let isFinal, _) = event, isFinal {
                gotFinal.fulfill()
            }
        }

        // Complete Utterance 1 and Utterance 2 in order via server events, verifying metrics stay aligned!
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"u1"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"u2"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"u1","transcript":"上"}"#)
        await fulfillment(of: [gotFinal], timeout: 2.0)

        guard case .userTranscript(let text, let isFinal, let metrics) = bridgedBox.last else {
            return XCTFail("Expected .userTranscript event")
        }
        XCTAssertEqual(text, "上")
        XCTAssertTrue(isFinal)
        XCTAssertEqual(try XCTUnwrap(metrics).peakRMS, 0.05, accuracy: 0.002)
    }
}
