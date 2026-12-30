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
    private(set) var resetCount = 0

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

    func reset() {
        lock.lock()
        resetCount += 1
        lock.unlock()
    }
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
        XCTAssertEqual(cfg.vadActiveTurnMinPeakRMS, 0.024, accuracy: 1e-6)

        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
        let collector = Issue18EventCollector()

        // 1) Mac mic floor (~0.002) and distant coworker (~0.008 < onset floor 0.00975) bypass Silero completely.
        // 2) Medium-far coworker (~0.012 >= onset floor 0.00975, < minUtterancePeakRMS 0.015) enters speech
        //    for 5 frames (200ms) + 5 frames (200ms) trailing floor and is rejected BEFORE ASR commit.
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
                model: .streamingASR,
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
        let distantCoworker = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
        let mediumFarCoworker = makeSinePCM16(durationMs: 40, targetRMS: 0.012)

        // Verify realistic RMS calibration of synthetic signals.
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: macMicFloor).rms, 0.002, accuracy: 0.0005)
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: distantCoworker).rms, 0.008, accuracy: 0.0005)
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: mediumFarCoworker).rms, 0.012, accuracy: 0.0005)

        // Idle Mac mic floor + distant 0.008 coworker stay strictly below the 0.00975 neural onset floor:
        // zero CoreML calls, zero `.speechStarted`, zero audio pushed!
        for _ in 0..<3 {
            await client.appendAudioPCM16(macMicFloor)
        }
        for _ in 0..<5 {
            await client.appendAudioPCM16(distantCoworker)
        }
        XCTAssertEqual(detector.evaluateCount, 0)
        XCTAssertEqual(collector.events.filter { $0 == .speechStarted }.count, 0)
        XCTAssertFalse(collector.outboundTypes.contains("input_audio_buffer.append"))

        // Medium-far 0.012 coworker clears onset floor (0.00975) but stays below minUtterancePeakRMS (0.015):
        // rejected cleanly before commit with `input_audio_buffer.clear` and `vad.far_field_rejected`.
        for _ in 0..<5 {
            await client.appendAudioPCM16(mediumFarCoworker)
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
        XCTAssertEqual(try XCTUnwrap(event["peak_rms"] as? Double), 0.012, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(event["mean_rms"] as? Double), 0.012, accuracy: 0.001)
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
                model: .streamingASR,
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
            activeTurnMinPeakRMS: EnvConfig.defaultVADActiveTurnMinPeakRMS
        )
        XCTAssertEqual(guardPolicy.activeTurnMinPeakRMS, 0.024, accuracy: 1e-6)

        let lowEnergyCoworker = SpeechUtteranceMetrics(peakRMS: 0.018, meanRMS: 0.015, speechDurationMs: 600, frameCount: 15)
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

        // Low-RMS coworker sentences from trace 9ec7df4d (0.018 < 0.024) must be rejected by activeTurnMinPeakRMS:
        for coworkerSentence in [
            "a.com redirect 到 b.com 。",
            "b.com boots at office 。",
            "对那如果我们每一跳都查",
            "对，那这是期待的行为就是得让他把它加到白名单里。"
        ] {
            let decision = guardPolicy.evaluate(transcript: coworkerSentence, utteranceMetrics: lowEnergyCoworker)
            XCTAssertEqual(decision, .ignore(reason: "low_energy_during_active_turn"))
        }

        // Explicit control commands & soft-voice / AirPods urgent commands (peakRMS = 0.020) must be allowed:
        for cmd in [
            "停止", "停", "停停停", "停，别发了", "停别发了", "先停一下", "快停下",
            "取消", "别动", "别发", "别点", "不要发", "不要点",
            "算了", "算了吧", "等一下", "等等", "暂停",
            "换", "换个", "换一个", "换一个方向", "快点", "慢点", "更快", "更慢",
            "stop", "Cancel!", "wait", "pause", "abort", "faster", "slower",
            "please stop", "oh, please stop", "don't send", "dont send", "hey wait", "no, cancel"
        ] {
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: nearFieldUser),
                .allow(reason: "explicit_control_command"),
                "Explicit control command '\(cmd)' must interrupt immediately"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: softControlUser),
                .allow(reason: "explicit_control_command"),
                "Soft-voice/AirPods urgent command '\(cmd)' at 0.020 (>= 0.015) must still interrupt"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: cmd, utteranceMetrics: farFieldGhost),
                .ignore(reason: "far_field_ghost"),
                "Far-field ghost '\(cmd)' below minUtterancePeakRMS must be rejected"
            )
        }

        for dir in [
            "上", "下", "左", "右", "上。",
            "往上", "往下", "往左", "往右", "向上", "向下", "向左", "向右",
            "up", "down", "left", "right", "go up", "go down", "go left", "go right"
        ] {
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: nearFieldUser),
                .allow(reason: "directional_command"),
                "Directional command '\(dir)' must interrupt immediately"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: softControlUser),
                .allow(reason: "directional_command"),
                "Soft-voice/AirPods directional command '\(dir)' at 0.020 (>= 0.015) must interrupt"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: dir, utteranceMetrics: farFieldGhost),
                .ignore(reason: "far_field_ghost")
            )
        }

        // Near-field substantive redirect interrupts immediately:
        XCTAssertEqual(
            guardPolicy.evaluate(transcript: "打开终端检查日志", utteranceMetrics: nearFieldUser),
            .allow(reason: "substantive_near_field")
        )
    }

    @MainActor
    func testDesktopSessionIgnoresBackgroundChatterDuringActiveTurnAndAllowsIntentionalBargeIn() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue18-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class CaptureCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func increment() { lock.lock(); n += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let captureCounter = CaptureCounter()
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(config: cfg, directory: tmpDir, enabledOverride: true)
        let env = DesktopEnvironment(
            captureFrame: { _ in
                captureCounter.increment()
                return frame
            },
            audioStart: {},
            postActionSleep: { _ in }
        )

        final class SoftControlRedirectRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                if input.state == .running && input.speechConfirmed {
                    let segs = ActiveTurnBargeInGuard.normalizedSegments(from: input.text)
                    if ActiveTurnBargeInGuard.isStandaloneBrake(segs)
                        || LlamaGemmaDecisionSidecar.isPureEmergencyBrake(input.text) {
                        return VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 1.0], latencyMs: 0.0, shortCircuitedReason: "brake_only")
                    }
                    return VoiceRouterVerdict(
                        decision: .redirect,
                        probabilities: [.redirect: 0.95],
                        latencyMs: 1.0,
                        shortCircuitedReason: "fallback:test_barge_in"
                    )
                }
                return CloudDecisionSidecarClient.deterministicFallbackRoute(input, reason: "test")
            }
        }
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env,
            voiceRouter: SoftControlRedirectRouter()
        )

        // Start Turn 1 (real user request) -> hasActiveTurn == true, state.phase == .thinking.
        session.submitTextPrompt("帮我打开 teams ，然后给伊森赵发一条消息说晚上好。")
        let turn1Sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(turn1Sent)
        XCTAssertEqual(state.phase, .thinking)
        let capturesAfterTurn1 = captureCounter.value

        let lowEnergyCoworker = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.015, speechDurationMs: 500, frameCount: 12)
        let nearFieldUser = SpeechUtteranceMetrics(peakRMS: 0.065, meanRMS: 0.050, speechDurationMs: 160, frameCount: 4)

        // Background chatter arrives while Turn 1 is still active -> must NOT flip phase, prewarm a screenshot, or interrupt!
        session.dispatchEventForTesting(.speechStarted)
        XCTAssertEqual(state.phase, .thinking, ".speechStarted during active turn must not clobber HUD working phase")
        session.dispatchEventForTesting(.userTranscript("因为", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("因为因为", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("讲。", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("是的，然后。", isFinal: true, utteranceMetrics: nearFieldUser))
        session.dispatchEventForTesting(.userTranscript("a.com redirect 到 b.com 。", isFinal: true, utteranceMetrics: lowEnergyCoworker))

        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(captureCounter.value, capturesAfterTurn1, "Active-turn .speechStarted and interim transcripts must not trigger prewarm screenshot captures")
        XCTAssertNil(session.prewarmedFrame)
        XCTAssertNil(session.speechOnsetSnapshot)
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

        // A brake ends the task locally (0 LLM turns), including soft urgent stops at 0.020 RMS.
        let softControl = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.016, speechDurationMs: 160, frameCount: 4)
        for (index, (stop, stopMetrics)) in [("停止", nearFieldUser), ("stop", softControl)].enumerated() {
            if index > 0 {
                session.submitTextPrompt("Next task")
                let started = await waitUntil { await transport.sentTurns.count == 2 }
                XCTAssertTrue(started)
            }
            let epoch = session.turnEpoch
            session.dispatchEventForTesting(.userTranscript(stop, isFinal: true, utteranceMetrics: stopMetrics))
            XCTAssertGreaterThan(session.turnEpoch, epoch)
            let cancelled = await waitUntil { await transport.cancelResponseCount == index + 1 }
            XCTAssertTrue(cancelled)
            let sent = await transport.sentTurns.count
            XCTAssertEqual(sent, index + 1)
        }
        session.submitTextPrompt("Active turn for soft control")
        let turn3Ready = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(turn3Ready)
        session.dispatchEventForTesting(.userTranscript("换一个方向", isFinal: true, utteranceMetrics: softControl))
        let turn4Sent = await waitUntil { await transport.sentTurns.count == 4 }
        XCTAssertTrue(turn4Sent, "Soft '换一个方向' must interrupt active turn immediately")
        session.dispatchEventForTesting(.userTranscript("上", isFinal: true, utteranceMetrics: softControl))
        let turn5Sent = await waitUntil { await transport.sentTurns.count == 5 }
        XCTAssertTrue(turn5Sent, "Soft single-syllable '上' must interrupt active turn immediately")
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
        let transcriptionCfg = ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: customEnv)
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
                model: .streamingASR,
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

        // 4. End-to-end threading through ResponsesVoiceDirectTransport -> RealtimeEvent.userTranscript carries exact metrics.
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
        let responsesClient = ResponsesClient(config: cfg, model: "gpt-4.1")
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            transcriptionClient: client,
            responsesClient: responsesClient
        )
        let gotFinal = expectation(description: "Received final userTranscript with metrics")
        await transport.setEventHandler { event in
            bridgedBox.append(event)
            if case .userTranscript(_, let isFinal, _, _) = event, isFinal {
                gotFinal.fulfill()
            }
        }

        // Complete Utterance 1 and Utterance 2 in order via server events, verifying metrics stay aligned!
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"u1"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"u2"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"u1","transcript":"上"}"#)
        await fulfillment(of: [gotFinal], timeout: 2.0)

        guard case .userTranscript(let text, let isFinal, let metrics, _) = bridgedBox.last else {
            return XCTFail("Expected .userTranscript event")
        }
        XCTAssertEqual(text, "上")
        XCTAssertTrue(isFinal)
        XCTAssertEqual(try XCTUnwrap(metrics).peakRMS, 0.05, accuracy: 0.002)
    }

    // MARK: - 6. PR #39 Review Regressions (FIFO Alignment, Dormant Near-Field Floor, Overlap, P2 Polish)

    func testPendingCommitMetricsStaysAlignedAcrossCommitErrorSendFailureAndTransportDrop() async throws {
        final class FailOnceCommitGate: @unchecked Sendable {
            private let lock = NSLock()
            var shouldFailNextCommit = false
            func takeShouldFail() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                let val = shouldFailNextCommit
                shouldFailNextCommit = false
                return val
            }
            func armFailure() {
                lock.lock()
                shouldFailNextCommit = true
                lock.unlock()
            }
        }

        let failGate = FailOnceCommitGate()
        let collector = Issue18EventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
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
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { raw in
                if raw.contains("\"input_audio_buffer.commit\""), failGate.takeShouldFail() {
                    throw AzureTranscriptionError.notConnected
                }
                collector.recordOutbound(raw)
            },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            reconnectBackoffSeconds: [0.01]
        )
        await client.setEventHandler { collector.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let silence40 = makeSinePCM16(durationMs: 40, targetRMS: 0.0)

        // 1) sendJSON failure rolls back FIFO entry AND suppresses orphan `.speechStopped`.
        failGate.armFailure()
        for _ in 0..<2 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.04)) }
        for _ in 0..<2 { await client.appendAudioPCM16(silence40) }
        XCTAssertEqual(collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count, 0)

        // 2) Utterance A (peak 0.05) commits -> server returns commit error (input_audio_buffer_commit_empty).
        //    Then explicit manual commit outside speech -> nil entry.
        //    Then Utterance B (peak 0.14) commits -> server acks manual item + Utterance B.
        for _ in 0..<2 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.05)) }
        for _ in 0..<2 { await client.appendAudioPCM16(silence40) }
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"input_audio_buffer_commit_empty","message":"Error committing input audio buffer: buffer too small"}}"#)

        try await client.commitAudioBuffer() // outside speech -> nil FIFO slot
        for _ in 0..<2 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.14)) }
        for _ in 0..<2 { await client.appendAudioPCM16(silence40) }

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_manual"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_b"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_manual","transcript":"manual"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_b","transcript":"近场命令"}"#)

        let completedEvents: [(String, String, SpeechUtteranceMetrics?)] = collector.events.compactMap {
            if case .completed(let id, let text, let metrics) = $0 { return (id, text, metrics) }
            return nil
        }
        XCTAssertEqual(completedEvents.count, 2)
        XCTAssertEqual(completedEvents[0].0, "item_manual")
        XCTAssertNil(completedEvents[0].2, "Manual non-VAD commit must stay nil without stealing Utterance B's metrics")
        XCTAssertEqual(completedEvents[1].0, "item_b")
        XCTAssertEqual(try XCTUnwrap(completedEvents[1].2).peakRMS, 0.14, accuracy: 0.003)

        // 3) Transport drop clears stale commit tracking state so post-reconnect completions stay aligned.
        for _ in 0..<2 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.07)) }
        for _ in 0..<2 { await client.appendAudioPCM16(silence40) }
        await client.simulateTransportDropForTesting(reason: "drop")
        try? await Task.sleep(nanoseconds: 40_000_000)
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        for _ in 0..<2 { await client.appendAudioPCM16(makeSinePCM16(durationMs: 40, targetRMS: 0.19)) }
        for _ in 0..<2 { await client.appendAudioPCM16(silence40) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_after_drop"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_after_drop","transcript":"恢复后"}"#)

        let postDropCompleted = collector.events.compactMap { event -> SpeechUtteranceMetrics? in
            if case .completed(let id, _, let metrics) = event, id == "item_after_drop" { return metrics }
            return nil
        }
        XCTAssertEqual(try XCTUnwrap(postDropCompleted.last).peakRMS, 0.19, accuracy: 0.003)
    }

    func testFarFieldSpeechDoesNotWakeDormantWSOrTriggerNeuralOnsetWhileSoftNearFieldPasses() async throws {
        // 1) Pure HybridVoiceActivityDetector neural onset, standby, dormant wake, forceEndTurn reset, and shouldClearBuffer chunk strip.
        let detector = Issue18StubSpeechDetector(probabilities: [0.95, 0.95, 0.95, 0.95, 0.95, 0.95])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 120,
            maxTurnSeconds: 0.12,
            preRollChunks: 2,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: 0.004,
            minUtterancePeakRMS: 0.015
        )
        let vad = HybridVoiceActivityDetector(configuration: vadCfg, speechDetector: detector)
        XCTAssertEqual(vad.effectiveNeuralOnsetRMSFloor, 0.00975, accuracy: 1e-5)

        let farField006 = makeSinePCM16(durationMs: 40, targetRMS: 0.006)
        let farField008 = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
        let softNearField012 = makeSinePCM16(durationMs: 40, targetRMS: 0.012)
        let nearField025 = makeSinePCM16(durationMs: 40, targetRMS: 0.025)

        // Far-field 0.006 and 0.008 MUST NOT trigger neural onset, standby speech, or dormant wake.
        XCTAssertFalse(vad.process(farField006).didStartSpeech)
        XCTAssertFalse(vad.process(farField008).didStartSpeech)
        XCTAssertFalse(vad.observeStandbyFrame(farField006))
        XCTAssertFalse(vad.observeStandbyFrame(farField008))
        XCTAssertNil(vad.evaluateDormantWakeFrame(farField006))
        XCTAssertNil(vad.evaluateDormantWakeFrame(farField008))
        XCTAssertEqual(detector.evaluateCount, 0, "Sub-floor far-field frames must bypass neural inference")

        // Near-field soft onset (0.012 >= 0.00975) wakes dormant WS cleanly and carries pre-roll.
        let wakeChunks = try XCTUnwrap(vad.evaluateDormantWakeFrame(softNearField012))
        XCTAssertEqual(wakeChunks.count, 3) // 2 pre-roll + 1 wake frame

        // P2: forceEndTurn() resets dirty neural detector state so stale LSTM state never lingers.
        let onset = vad.process(nearField025)
        XCTAssertTrue(onset.didStartSpeech)
        let resetsBeforeForceEnd = detector.resetCount
        let forced = vad.forceEndTurn()
        XCTAssertTrue(forced.didEndSpeech)
        XCTAssertEqual(detector.resetCount, resetsBeforeForceEnd + 1, "forceEndTurn() must reset dirty neural detector")

        // P2: shouldClearBuffer == true empties chunksToSend unconditionally even on a speech frame hitting maxTurnSeconds.
        let farFieldSpeechFrame = makeSinePCM16(durationMs: 40, targetRMS: 0.011)
        _ = vad.process(farFieldSpeechFrame) // 40ms
        _ = vad.process(farFieldSpeechFrame) // 80ms
        let cappedDecision = vad.process(farFieldSpeechFrame) // 120ms hits maxTurnSeconds while isSpeechFrame == true, peak 0.011 < 0.015
        XCTAssertTrue(cappedDecision.didEndSpeech)
        XCTAssertTrue(cappedDecision.rejectedAsFarField)
        XCTAssertTrue(cappedDecision.shouldClearBuffer)
        XCTAssertTrue(cappedDecision.chunksToSend.isEmpty, "shouldClearBuffer must unconditionally empty chunksToSend")

        // 2) Dormant AzureTranscriptionClient stays dormant on 0.008 coworker speech and wakes on 0.025 near-field speech.
        let collector = Issue18EventCollector()
        let dormantDetector = Issue18StubSpeechDetector(probabilities: [0.95, 0.95])
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: HybridVoiceActivityDetector.Configuration(
                    sampleRate: 24_000,
                    silenceDurationMs: 120,
                    preRollChunks: 2,
                    neuralMinSpeechMs: 80,
                    neuralMinOnsetFrames: 1,
                    sileroRMSPreGateThreshold: 0.004,
                    minUtterancePeakRMS: 0.015
                )
            ),
            outboundSenderOverride: { collector.recordOutbound($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: dormantDetector,
            useDefaultSpeechDetector: false
        )
        await client.setEventHandler { collector.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle timeout"}}"#)
        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)

        // Feed far-field 0.006–0.008 frames while dormant: MUST stay dormant, 0 reconnects, 0 `.speechStarted`.
        await client.appendAudioPCM16(farField006)
        await client.appendAudioPCM16(farField008)
        let stillDormant = await client.currentHandshakeState()
        let reconnectsAfterFarField = await client.totalReconnectCount()
        XCTAssertEqual(stillDormant, .dormant)
        XCTAssertEqual(reconnectsAfterFarField, 0)
        XCTAssertEqual(collector.events.filter { $0 == .speechStarted }.count, 0)

        // Feed near-field 0.025 frame: wakes dormant WS immediately.
        await client.appendAudioPCM16(nearField025)
        let wokeState = await client.currentHandshakeState()
        XCTAssertEqual(wokeState, .awaitingSessionCreated)
        XCTAssertEqual(collector.events.filter { $0 == .speechStarted }.count, 1)

        // 3) flushTurnIfSpeaking when disconnected/idle never emits an orphan `.speechStopped`.
        await client.disconnect()
        let stoppedBeforeFlush = collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count
        try await client.flushTurnIfSpeaking()
        let stoppedAfterFlush = collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count
        XCTAssertEqual(stoppedAfterFlush, stoppedBeforeFlush)
    }

    func testOverlappingCompletionsPreserveU2MetricsAndLatencyWithoutClobber() async throws {
        final class OverlapMockSTT: AzureTranscriptionTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var handler: (@Sendable (AzureTranscriptionEvent) -> Void)?
            var clientLatencyConsumedCount = 0
            var clientStoredLatency: Double? = 999.0

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                lock.withLock { self.handler = handler }
            }
            func emit(_ event: AzureTranscriptionEvent) {
                lock.lock()
                let h = handler
                lock.unlock()
                h?(event)
            }
            func connect() async throws {}
            func disconnect() async {}
            func connected() async -> Bool { true }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
            nonisolated func consumeLastEndpointLatencyMs() -> Double? {
                lock.lock()
                defer { lock.unlock() }
                clientLatencyConsumedCount += 1
                let v = clientStoredLatency
                clientStoredLatency = nil
                return v
            }
        }

        final class TranscriptRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(String, SpeechUtteranceMetrics?)] = []
            func append(_ text: String, _ metrics: SpeechUtteranceMetrics?) {
                lock.lock()
                items.append((text, metrics))
                lock.unlock()
            }
            var snapshot: [(String, SpeechUtteranceMetrics?)] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let mockSTT = OverlapMockSTT()
        let recorder = TranscriptRecorder()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            transcriptionClient: mockSTT,
            responsesClient: ResponsesClient(config: cfg, model: "gpt-4.1")
        )

        let twoFinals = expectation(description: "Received both U1 and U2 final transcripts")
        twoFinals.expectedFulfillmentCount = 2
        await transport.setEventHandler { event in
            if case .userTranscript(let text, let isFinal, let metrics, _) = event, isFinal {
                recorder.append(text, metrics)
                twoFinals.fulfill()
            }
        }

        let m1 = SpeechUtteranceMetrics(peakRMS: 0.055, meanRMS: 0.040, speechDurationMs: 160, frameCount: 4)
        let m2 = SpeechUtteranceMetrics(peakRMS: 0.088, meanRMS: 0.070, speechDurationMs: 200, frameCount: 5)

        // U1 stops, then U2 stops BEFORE U1 completes.
        mockSTT.emit(.speechStopped(endpointLatencyMs: 180.0, metrics: m1))
        mockSTT.emit(.speechStopped(endpointLatencyMs: 210.0, metrics: m2))
        // U1 completes with item-correlated metrics `m1`: MUST NOT wipe U2's `lastSpeechStoppedMetrics` (`m2`)!
        mockSTT.emit(.completed(itemID: "u1", transcript: "上", metrics: m1))
        // U2 completes without explicit item metrics (`nil`): falls back cleanly to preserved `m2`!
        mockSTT.emit(.completed(itemID: "u2", transcript: "右", metrics: nil))

        await fulfillment(of: [twoFinals], timeout: 2.0)

        let finals = recorder.snapshot
        XCTAssertEqual(finals.count, 2)
        XCTAssertEqual(finals[0].0, "上")
        XCTAssertEqual(finals[0].1, m1)
        XCTAssertEqual(finals[1].0, "右")
        XCTAssertEqual(finals[1].1, m2, "Item-correlated U1 completion must NOT clobber U2's fallback metrics")

        // Consuming bridged endpoint latency returns 210.0 WITHOUT touching `mockSTT.consumeLastEndpointLatencyMs()`.
        XCTAssertEqual(try XCTUnwrap(transport.consumeLastEndpointLatencyMs()), 210.0, accuracy: 0.5)
        XCTAssertEqual(mockSTT.clientLatencyConsumedCount, 0, "Bridged latency consume must not steal transcriptionClient's slot")

        // Error clears `lastSpeechStoppedMetrics` so stale metrics never leak into a later nil-metrics completion.
        let postErrorFinal = expectation(description: "Received post-error completion")
        await transport.setEventHandler { event in
            if case .userTranscript(let text, let isFinal, let metrics, _) = event, isFinal {
                recorder.append(text, metrics)
                postErrorFinal.fulfill()
            }
        }
        mockSTT.emit(.speechStopped(endpointLatencyMs: 150.0, metrics: m1))
        mockSTT.emit(.error(code: "stt_err", message: "boom"))
        mockSTT.emit(.completed(itemID: "u3", transcript: "之后", metrics: nil))
        await fulfillment(of: [postErrorFinal], timeout: 2.0)
        XCTAssertNil(recorder.snapshot.last?.1, ".error must clear stale lastSpeechStoppedMetrics")
    }

    // MARK: - 7. Coalescing Un-Acted In-Flight Voice Transcripts

    @MainActor
    func testUnactedVoiceFragmentsCoalesceDiscardOnCancelSkipAfterActionAndExpireAfter10s() async throws {
        // 1. Explicit cancel/stop classifier matches cancellations while excluding pacing/direction commands.
        for cancelPhrase in [
            "停", "停止", "算了", "取消", "别发了", "不要", "不要了",
            "stop", "cancel", "never mind", "abort", "oh, please stop", "先停一下"
        ] {
            XCTAssertTrue(
                ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(cancelPhrase),
                "Expected '\(cancelPhrase)' to classify as explicit cancel/stop"
            )
        }
        for nonCancelPhrase in [
            "慢一点", "慢点", "快点", "不要太快", "上右", "下", "up", "slower", "faster", "click the stop button"
        ] {
            XCTAssertFalse(
                ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(nonCancelPhrase),
                "Expected '\(nonCancelPhrase)' NOT to classify as explicit cancel/stop"
            )
        }

        // 2. End-to-end DesktopSession coalescing with deterministic virtual clock.
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CFAbsoluteTime
            init(_ initial: CFAbsoluteTime) { self.value = initial }
            func now() -> CFAbsoluteTime { lock.withLock { value } }
            func advance(by delta: TimeInterval) { lock.withLock { value += delta } }
        }

        let clock = ClockBox(1_000.0)
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let pressedKeys = SharedLockedBox<[String]>([])
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in }
        )
        final class CoalesceRedirectRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                if input.state == .running && input.speechConfirmed {
                    if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(input.text) {
                        return VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 1.0], latencyMs: 0.0, shortCircuitedReason: "brake_only")
                    }
                    return VoiceRouterVerdict(
                        decision: .redirect,
                        probabilities: [.redirect: 0.95],
                        latencyMs: 1.0,
                        shortCircuitedReason: "fallback:test_coalesce"
                    )
                }
                return CloudDecisionSidecarClient.deterministicFallbackRoute(input, reason: "test")
            }
        }
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            voiceRouter: CoalesceRedirectRouter()
        )
        session.monotonicNowProvider = { clock.now() }

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.065, meanRMS: 0.050, speechDurationMs: 180, frameCount: 4)

        // Rapid consecutive un-acted voice turns ("慢一点" -> "上右" -> "下") during TTFT coalesce cleanly.
        session.dispatchEventForTesting(.userTranscript("慢一点", isFinal: true, utteranceMetrics: nearField))
        let sent1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent1)

        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.userTranscript("上右", isFinal: true, utteranceMetrics: nearField))
        let sent2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sent2)
        let turn2 = await transport.sentTurns[1]
        XCTAssertTrue(
            turn2.contains("[Earlier unexecuted voice]: 慢一点\n[Latest voice]: 上右"),
            "Turn 2 must coalesce un-acted Turn 1 voice fragment; got:\n\(turn2)"
        )

        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.userTranscript("下", isFinal: true, utteranceMetrics: nearField))
        let sent3 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(sent3)
        let turn3 = await transport.sentTurns[2]
        XCTAssertTrue(
            turn3.contains("[Earlier unexecuted voice]: 慢一点 | 上右\n[Latest voice]: 下"),
            "Turn 3 must retain both earlier un-acted fragments in layered format; got:\n\(turn3)"
        )

        // Explicit cancel ("算了") discards buffered un-acted fragments completely without coalescing.
        clock.advance(by: 0.8)
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: true, utteranceMetrics: nearField))
        let afterCancel = await transport.sentTurns.count
        XCTAssertEqual(afterCancel, 3, "A local stop must not wake the model")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)

        // Next voice utterance after cancel does NOT coalesce the cancel utterance itself.
        clock.advance(by: 0.5)
        session.dispatchEventForTesting(.userTranscript("上", isFinal: true, utteranceMetrics: nearField))
        let sent5 = await waitUntil { await transport.sentTurns.count == 4 }
        XCTAssertTrue(sent5)
        let turn5 = await transport.sentTurns[3]
        XCTAssertFalse(
            turn5.contains("[Earlier unexecuted voice]"),
            "Cancel utterance must not be captured into un-acted buffer; got:\n\(turn5)"
        )

        // Once a turn executes an action (`press up`), interrupting it MUST NOT coalesce its voice prompt.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press up\n"))
        let pressedUp = await waitUntil { pressedKeys.value == ["up"] }
        XCTAssertTrue(pressedUp)

        clock.advance(by: 0.5)
        session.dispatchEventForTesting(.userTranscript("左", isFinal: true, utteranceMetrics: nearField))
        let sent6 = await waitUntil { await transport.sentTurns.count == 5 }
        XCTAssertTrue(sent6)
        let turn6 = await transport.sentTurns[4]
        XCTAssertFalse(
            turn6.contains("[Earlier unexecuted voice]"),
            "Turn that already executed an action must NOT coalesce into the interrupting turn; got:\n\(turn6)"
        )
        XCTAssertTrue(turn6.contains("[EffectLedger]"))
        XCTAssertTrue(turn6.contains("press up"))
        // Complete the steered task before testing independent, unacted fragments.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let finished = await waitUntil { session.state.phase == .idle }
        XCTAssertTrue(finished)

        // Stale un-acted fragments (> 15.0s default window) expire instead of coalescing.
        session.dispatchEventForTesting(.userTranscript("expire this request", isFinal: true, utteranceMetrics: nearField))
        let pending = await waitUntil { await transport.sentTurns.count == 6 }
        XCTAssertTrue(pending)
        clock.advance(by: 15.5)
        session.dispatchEventForTesting(.userTranscript("右", isFinal: true, utteranceMetrics: nearField))
        let sent7 = await waitUntil { await transport.sentTurns.count == 7 }
        XCTAssertTrue(sent7)
        let turn7 = await transport.sentTurns[6]
        XCTAssertFalse(
            turn7.contains("[Earlier unexecuted voice]"),
            "Un-acted fragments older than 15.0s must expire; got:\n\(turn7)"
        )

        // Buffer enforces max 4 earlier fragments.
        var expectedTurns = 7
        for label in ["f1", "f2", "f3", "f4", "f5"] {
            clock.advance(by: 0.5)
            expectedTurns += 1
            let target = expectedTurns
            session.dispatchEventForTesting(.userTranscript(label, isFinal: true, utteranceMetrics: nearField))
            let reached = await waitUntil { await transport.sentTurns.count == target }
            XCTAssertTrue(reached)
        }
        let turn12 = await transport.sentTurns[11]
        XCTAssertTrue(
            turn12.contains("[Earlier unexecuted voice]: f1 | f2 | f3 | f4\n[Latest voice]: f5"),
            "Expected max 4 earlier fragments (f1..f4) before f5; got:\n\(turn12)"
        )

        // Explicit interrupt() clears the buffer cleanly.
        session.interrupt()
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
    }

    @MainActor
    func testAdversarialVoiceCoalescingMemoryLeakGuardSleepOnlyCoalesceAndBargeInCancelUnification() async throws {
        // 1. Narrowed `"don't"` / `"do not"`: coaching instructions are NOT cancels, while explicit
        //    cancel phrases (`"不要执行"`, `"forget it"`, `"don't send"`, `"do not run"`) pass BOTH
        //    the cancel classifier AND ActiveTurnBargeInGuard soft-voice RMS (0.020).
        let guardPolicy = ActiveTurnBargeInGuard(minUtterancePeakRMS: 0.015, activeTurnMinPeakRMS: 0.024)
        let softActiveUser = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.016, speechDurationMs: 220, frameCount: 6)

        for coachingPhrase in ["don't go so fast", "do not go too fast", "don't rush", "不要太快"] {
            XCTAssertFalse(
                ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(coachingPhrase),
                "Coaching phrase '\(coachingPhrase)' must NOT be misclassified as cancel"
            )
        }
        for explicitCancel in ["不要执行", "forget it", "oh, forget it", "don't send", "do not run", "don't click that"] {
            XCTAssertTrue(
                ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(explicitCancel),
                "Expected '\(explicitCancel)' to classify as explicit cancel"
            )
            XCTAssertEqual(
                guardPolicy.evaluate(transcript: explicitCancel, utteranceMetrics: softActiveUser),
                .allow(reason: "explicit_control_command"),
                "Explicit cancel '\(explicitCancel)' at soft active-turn RMS 0.020 must pass ActiveTurnBargeInGuard"
            )
        }

        // 2. Cancelled un-acted voice turn ("记住以后默认用英文" -> "算了") MUST NOT leak into unconsolidatedTrajectories.
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            postActionSleep: { _ in }
        )
        final class UnactedMergeTestRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                if input.state == .running && input.speechConfirmed {
                    if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(input.text) {
                        return VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 1.0], latencyMs: 0.0, shortCircuitedReason: "brake_only")
                    }
                    return VoiceRouterVerdict(
                        decision: .redirect,
                        probabilities: [.redirect: 0.95],
                        latencyMs: 1.0,
                        shortCircuitedReason: "fallback:test_unacted_merge"
                    )
                }
                return CloudDecisionSidecarClient.deterministicFallbackRoute(input, reason: "test")
            }
        }
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            voiceRouter: UnactedMergeTestRouter()
        )

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.065, meanRMS: 0.050, speechDurationMs: 180, frameCount: 4)
        session.dispatchEventForTesting(.userTranscript("记住以后默认用英文", isFinal: true, utteranceMetrics: nearField))
        let sent1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent1)

        session.dispatchEventForTesting(.userTranscript("算了", isFinal: true, utteranceMetrics: nearField))
        let afterBrake = await transport.sentTurns.count
        XCTAssertEqual(afterBrake, 1)
        XCTAssertEqual(session.state.phase, .idle)
        XCTAssertTrue(session.unconsolidatedTrajectories.isEmpty,
                      "Cancelled un-acted voice turn must never enter memory")

        // 3. A voice turn that ran ONLY `sleep` (zero external actions, zero VFS patches) and gets
        //    interrupted by a new voice turn MUST still coalesce instead of being swallowed.
        session.dispatchEventForTesting(.userTranscript("慢一点", isFinal: true, utteranceMetrics: nearField))
        let sent3 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sent3)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 100\n"))
        let sleepRan = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(sleepRan)

        session.dispatchEventForTesting(.userTranscript("上右", isFinal: true, utteranceMetrics: nearField))
        let sent4 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(sent4)
        let turn4 = await transport.sentTurns[2]
        XCTAssertTrue(
            turn4.contains("[Earlier unexecuted voice]: 慢一点\n[Latest voice]: 上右"),
            "Sleep-only interrupted turn with zero external actions must still coalesce; got:\n\(turn4)"
        )

        // Soft-voice `"forget it"` (0.020 RMS >= 0.015 base floor) MUST brake locally and clear buffer.
        session.dispatchEventForTesting(.userTranscript("forget it", isFinal: true, utteranceMetrics: softActiveUser))
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Soft-voice 'forget it' must brake immediately and clear unacted buffer")
        XCTAssertEqual(session.state.phase, .idle)
        let afterSoftBrake = await transport.sentTurns.count
        XCTAssertEqual(afterSoftBrake, 3, "Local brake must not send a model request")
    }

    private final class DeferredTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: CFAbsoluteTime
        init(_ initial: CFAbsoluteTime) { self.value = initial }
        func now() -> CFAbsoluteTime { lock.withLock { value } }
        func advance(by delta: TimeInterval) { lock.withLock { value += delta } }
    }

    @MainActor
    func testFinalArrivingWhileNewerSpeechIsActiveDefersAndCoalescesIntoSingleTurnWithZeroWastedRequests() async throws {
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let clock = DeferredTestClock(30_000.0)
        let telemetryFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue83-defer-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: telemetryFile) }

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            postActionSleep: { _ in }
        )
        let state = AppState()
        state.isVoiceActive = true
        state.phase = .listening
        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY_KEEP_TEXT": "1"]),
            enabledOverride: true,
            eventsFileURL: telemetryFile
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        session.monotonicNowProvider = { clock.now() }

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.08, meanRMS: 0.055, speechDurationMs: 420, frameCount: 11)

        // Simulate `s02_01_granular.wav` ("点新游戏，然后左、下、左、上") splitting across 440-480ms pauses
        // where each newer clause starts speaking BEFORE the previous clause's ASR Final arrives.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: false, itemID: "item_A"))
        session.dispatchEventForTesting(.speechStopped)

        // B starts speaking BEFORE A's Final arrives (`voiceUtteranceActive == true`, `activeUtteranceID == nil`).
        clock.advance(by: 0.08)
        session.dispatchEventForTesting(.speechStarted)
        // A's Final arrives while B is actively speaking -> MUST defer into unactedVoiceBuffer with 0 LLM requests.
        clock.advance(by: 0.20)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: true, utteranceMetrics: nearField, itemID: "item_A"))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterA = await transport.sentTurns.count
        XCTAssertEqual(sentAfterA, 0, "Utterance A arriving while B is speaking must NOT launch a doomed LLM turn")
        XCTAssertEqual(session.unactedVoiceBuffer.count, 1)
        XCTAssertEqual(state.phase, .listening, "Deferring A must preserve active listening state without flickering to .thinking")

        // B receives partial, stops, C starts speaking AND receives partial before B's Final arrives.
        session.dispatchEventForTesting(.userTranscript("然后左", isFinal: false, itemID: "item_B"))
        session.dispatchEventForTesting(.speechStopped)
        clock.advance(by: 0.08)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("下", isFinal: false, itemID: "item_C"))
        clock.advance(by: 0.20)
        session.dispatchEventForTesting(.userTranscript("然后左", isFinal: true, utteranceMetrics: nearField, itemID: "item_B"))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterB = await transport.sentTurns.count
        XCTAssertEqual(sentAfterB, 0, "Utterance B arriving while C is speaking must also defer with 0 LLM requests")
        XCTAssertEqual(session.unactedVoiceBuffer.count, 2)

        // C stops (even without partial on D), D starts speaking before C's Final arrives.
        session.dispatchEventForTesting(.speechStopped)
        clock.advance(by: 0.08)
        session.dispatchEventForTesting(.speechStarted)
        clock.advance(by: 0.20)
        session.dispatchEventForTesting(.userTranscript("下", isFinal: true, utteranceMetrics: nearField, itemID: "item_C"))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterC = await transport.sentTurns.count
        XCTAssertEqual(sentAfterC, 0, "Utterance C arriving while D is speaking must also defer with 0 LLM requests")
        XCTAssertEqual(session.unactedVoiceBuffer.count, 3)

        // Finally D ends cleanly with no trailing speech -> ONE single LLM turn containing all 4 clauses!
        session.dispatchEventForTesting(.userTranscript("左上", isFinal: false, itemID: "item_D"))
        session.dispatchEventForTesting(.speechStopped)
        clock.advance(by: 0.25)
        session.dispatchEventForTesting(.userTranscript("左上", isFinal: true, utteranceMetrics: nearField, itemID: "item_D"))
        let sentMerged = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sentMerged)
        let mergedTurn = await transport.sentTurns[0]
        XCTAssertTrue(
            mergedTurn.contains("[Earlier unexecuted voice]: 点新游戏 | 然后左 | 下\n[Latest voice]: 左上"),
            "Final turn must coalesce all deferred clauses into a single LLM request; got:\n\(mergedTurn)"
        )

        // Finish turn cleanly so we can also verify the anonymous (`itemID == nil`) split path.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let turn1Done = await waitUntil { state.phase == .listening }
        XCTAssertTrue(turn1Done)
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)

        // Anonymous (`itemID == nil`) split: A stops -> B starts -> A Final defers -> B stops & Final merges into 1 turn.
        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("再快一点", isFinal: true, utteranceMetrics: nearField))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterAnonA = await transport.sentTurns.count
        XCTAssertEqual(sentAfterAnonA, 1, "Anonymous A arriving while B is speaking must defer with 0 extra LLM requests")
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("用最快速度玩", isFinal: true, utteranceMetrics: nearField))
        let sentMergedAnon = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sentMergedAnon)
        let turn2 = await transport.sentTurns[1]
        XCTAssertTrue(
            turn2.contains("[Earlier unexecuted voice]: 再快一点\n[Latest voice]: 用最快速度玩"),
            "Anonymous deferred fragment must coalesce into B's turn; got:\n\(turn2)"
        )

        // Verify telemetry recorded deferred buffering and deferred-before-submit coalescing.
        let rawTelemetry = try String(contentsOf: telemetryFile, encoding: .utf8)
        let events = rawTelemetry
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
        let deferredEvents = events.filter { ($0["name"] as? String) == "voice.fragment_deferred_while_speaking" }
        XCTAssertEqual(deferredEvents.count, 4)
        let coalescedEvents = events.filter {
            ($0["name"] as? String) == "voice.unacted_coalesced"
                && ($0["deferred_before_submit"] as? Bool) == true
        }
        XCTAssertEqual(coalescedEvents.count, 2)
        session.interrupt(playCue: false)
    }

    @MainActor
    func testDeferredVoiceFragmentFlushesSafelyWhenNewerUtteranceCompletesEmptyOrTimesOut() async throws {
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let clock = DeferredTestClock(40_000.0)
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
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.monotonicNowProvider = { clock.now() }
        session.speechStoppedFinalTimeoutSeconds = 0.05

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.07, meanRMS: 0.05, speechDurationMs: 360, frameCount: 9)

        // Subcase 1: A ("点新游戏") is deferred while B (cough/key-click) is speaking, then B completes empty `""`.
        // Safety net MUST flush A immediately as a clean single-utterance prompt so real speech is never swallowed.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: false, itemID: "item_A1"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: true, utteranceMetrics: nearField, itemID: "item_A1"))
        let sentBeforeEmptyB = await transport.sentTurns.count
        XCTAssertEqual(sentBeforeEmptyB, 0)

        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("", isFinal: true, itemID: "item_B1"))
        let flushed1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(flushed1, "Empty completion of newer utterance B must immediately flush deferred fragment A")
        let flushedTurn1 = await transport.sentTurns[0]
        XCTAssertTrue(flushedTurn1.contains("User request:\n点新游戏"), "Single flushed fragment should submit unwrapped; got:\n\(flushedTurn1)")
        XCTAssertFalse(flushedTurn1.contains("[Earlier unexecuted voice]"))

        // Complete turn 1 cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let done1 = await waitUntil { state.phase == .listening }
        XCTAssertTrue(done1)

        // Subcase 2: Two fragments ("点新游戏", "然后左") deferred, then C stops and times out without a Final.
        // Watchdog timeout MUST flush both deferred fragments coalesced together.
        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: false, itemID: "item_A2"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: true, utteranceMetrics: nearField, itemID: "item_A2"))
        session.dispatchEventForTesting(.userTranscript("然后左", isFinal: false, itemID: "item_B2"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("然后左", isFinal: true, utteranceMetrics: nearField, itemID: "item_B2"))
        session.dispatchEventForTesting(.speechStopped)
        let sentBeforeTimeout = await transport.sentTurns.count
        XCTAssertEqual(sentBeforeTimeout, 1)

        // Wait for 50ms watchdog timeout on C to flush A2 + B2.
        let flushed2 = await waitUntil(timeoutSeconds: 1.0) { await transport.sentTurns.count == 2 }
        XCTAssertTrue(flushed2, "Watchdog timeout on newer utterance C must flush deferred fragments A2 + B2")
        let flushedTurn2 = await transport.sentTurns[1]
        XCTAssertTrue(
            flushedTurn2.contains("[Earlier unexecuted voice]: 点新游戏\n[Latest voice]: 然后左"),
            "Flushed multi-fragment buffer must coalesce earlier fragments cleanly; got:\n\(flushedTurn2)"
        )

        // Complete turn 2 cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let done2 = await waitUntil { state.phase == .listening }
        XCTAssertTrue(done2)

        // Subcase 3: Late empty A (`item_empty_A`) arriving right after B `.speechStarted` (while B has no partial yet)
        // MUST NOT wipe B's active listening state or break B's Final.
        session.speechStoppedFinalTimeoutSeconds = DesktopSession.defaultSpeechStoppedFinalTimeoutSeconds
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("呃", isFinal: false, itemID: "item_empty_A"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("", isFinal: true, itemID: "item_empty_A"))
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: false, itemID: "item_B3"))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)
        XCTAssertEqual(state.transcriptFeedback.text, "打开计算器")
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true, utteranceMetrics: nearField, itemID: "item_B3"))
        let sentB3 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(sentB3)
        let turnB3 = await transport.sentTurns[2]
        XCTAssertTrue(turnB3.contains("打开计算器"))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testDeferredVoiceFragmentExplicitCancelAndMuteSemantics() async throws {
        let frame = try makeSyntheticFrame()
        let transport = Issue18MockRealtimeTransport()
        let clock = DeferredTestClock(50_000.0)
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
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.monotonicNowProvider = { clock.now() }

        let nearField = SpeechUtteranceMetrics(peakRMS: 0.07, meanRMS: 0.05, speechDurationMs: 320, frameCount: 8)

        // 1. A ("点新游戏") deferred while B is speaking -> B says "算了" -> 0ms local `.stop`
        //    discards A and sends ZERO cloud LLM requests.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: false, itemID: "item_C1"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点新游戏", isFinal: true, utteranceMetrics: nearField, itemID: "item_C1"))
        XCTAssertEqual(session.unactedVoiceBuffer.count, 1)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: true, utteranceMetrics: nearField, itemID: "item_C2"))
        await session.awaitVoiceRouterDrainForTesting()
        let sentCountAfterCancel = await transport.sentTurns.count
        XCTAssertEqual(sentCountAfterCancel, 0, "Idle .stop ('算了') must clear deferred fragments locally with 0 cloud LLM requests")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertTrue(session.transcriptFeed.isEmpty)
        XCTAssertEqual(state.phase, .listening)

        // 2. Preempted cancel A ("算了") arriving while B ("打开日历") is speaking clears earlier deferred
        //    fragments without launching a turn for "算了" or wiping B.
        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("发邮件", isFinal: false, itemID: "item_D0"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("发邮件", isFinal: true, utteranceMetrics: nearField, itemID: "item_D0"))
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: false, itemID: "item_D1"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: true, utteranceMetrics: nearField, itemID: "item_D1"))
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Preempted explicit cancel must clear earlier buffered fragments")
        let sentBeforeD2 = await transport.sentTurns.count
        XCTAssertEqual(sentBeforeD2, 0, "Preempted cancel must not launch a turn while B is speaking")
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true, utteranceMetrics: nearField, itemID: "item_D2"))
        let sentD2 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sentD2)
        let turnD2 = await transport.sentTurns[0]
        XCTAssertTrue(turnD2.contains("User request:\n打开日历"))
        XCTAssertFalse(turnD2.contains("发邮件"))

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let doneD2 = await waitUntil { state.phase == .listening }
        XCTAssertTrue(doneD2)

        // 3. Muting after A was deferred clears the buffer so A never resurrects after unmuting.
        clock.advance(by: 1.0)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("临时草稿", isFinal: false, itemID: "item_M1"))
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("临时草稿", isFinal: true, utteranceMetrics: nearField, itemID: "item_M1"))
        XCTAssertEqual(session.unactedVoiceBuffer.count, 1)
        session.toggleMute() // mute
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Muting must discard deferred voice fragments")
        session.toggleMute() // unmute
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("查看天气", isFinal: true, utteranceMetrics: nearField, itemID: "item_M2"))
        let sentM2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sentM2)
        let turnM2 = await transport.sentTurns[1]
        XCTAssertFalse(turnM2.contains("临时草稿"))
        XCTAssertTrue(turnM2.contains("User request:\n查看天气"))
        session.interrupt(playCue: false)
    }
}
