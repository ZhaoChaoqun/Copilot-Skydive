import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles

private final class SteppedMockClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 100.0) {
        self.current = start
    }

    var now: TimeInterval {
        lock.withLock { current }
    }

    func advance(ms: Double) {
        lock.withLock { current += ms / 1000.0 }
    }
}

private final class SteppedSequencePredictor: AcousticTurnPredictor, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Double?]
    private let fallback: Double?
    private let inferenceMs: Double
    private(set) var callCount = 0

    init(responses: [Double?], fallback: Double? = nil, inferenceMs: Double = 8.0) {
        self.responses = responses
        self.fallback = fallback
        self.inferenceMs = inferenceMs
    }

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        predictEndOfTurnWithTiming(pcm24kMono: pcm24kMono)?.probability
    }

    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        let prob = responses.isEmpty ? fallback : responses.removeFirst()
        guard let prob else { return nil }
        return AcousticTurnPrediction(probability: prob, inferenceMs: inferenceMs)
    }
}

private final class SteppedStubSpeechDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "stub_silero_vad"
    private let lock = NSLock()
    private var probabilities: [Float?]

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
        guard !probabilities.isEmpty else {
            return SpeechActivityEvaluation(probability: 0.0, isSpeech: false, inferenceMs: 0.2, detectorName: name)
        }
        guard let prob = probabilities.removeFirst() else { return nil }
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(probability: prob, isSpeech: prob >= threshold, inferenceMs: 0.2, detectorName: name)
    }

    func reset() {}
}

private final class SteppedOutboundAndEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var payloads: [String] = []
    private var recordedEvents: [AzureTranscriptionEvent] = []

    func recordOutbound(_ raw: String) {
        lock.withLock { payloads.append(raw) }
    }

    func recordEvent(_ event: AzureTranscriptionEvent) {
        lock.withLock { recordedEvents.append(event) }
    }

    var outboundTypes: [String] {
        lock.withLock {
            payloads.compactMap { raw in
                guard let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = obj["type"] as? String else {
                    return nil
                }
                return type
            }
        }
    }

    var events: [AzureTranscriptionEvent] {
        lock.withLock { recordedEvents }
    }
}

// MARK: - SteppedSmartTurnAndPartialShadowTests

final class SteppedSmartTurnAndPartialShadowTests: XCTestCase {

    // MARK: - Audio & Telemetry Helpers

    /// Generates a deterministic 24 kHz mono PCM16 sine wave calibrated to `targetRMS` (`peak = rms * sqrt(2)`).
    private func makeSinePCM16(durationMs: Int, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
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

    // MARK: - 1. Stepped Smart-Turn Early Endpointing (220ms vs Standard >= 360ms)

    func testSteppedSmartTurnCommitsEarlyAtExact220msOnlyWhenProbMeets092() {
        let predictor = SteppedSequencePredictor(responses: [0.92], inferenceMs: 7.5)
        let cfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.02,
            speechStopThreshold: 0.01,
            silenceDurationMs: 600,
            minSpeechMs: 120,
            preRollChunks: 1,
            minOnsetFrames: 2,
            smartTurnProbeSilenceMs: 360,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200,
            minUtterancePeakRMS: 0.015,
            earlySmartTurnMinSilenceMs: 220,
            earlySmartTurnThreshold: 0.92
        )
        let vad = HybridVoiceActivityDetector(configuration: cfg, predictor: predictor)

        let speech = makeSinePCM16(durationMs: 20, targetRMS: 0.06)
        let floor = makeSinePCM16(durationMs: 20, targetRMS: 0.002)

        // 160 ms of near-field speech (8 x 20 ms >= 120 ms minSpeechMs)
        for _ in 0..<8 { _ = vad.process(speech) }
        XCTAssertTrue(vad.isSpeaking)

        // 20..200 ms (10 x 20 ms) trailing silence -> no early probe yet
        for step in 1...10 {
            let d = vad.process(floor)
            XCTAssertFalse(d.shouldCommit, "Must not commit at \(step * 20) ms")
            XCTAssertNil(d.smartTurnProbe)
        }
        XCTAssertEqual(predictor.callCount, 0)

        // 220 ms (11th 20 ms frame) -> early probe runs and commits because prob 0.92 >= 0.92!
        let commit = vad.process(floor)
        XCTAssertEqual(predictor.callCount, 1)
        XCTAssertTrue(commit.didEndSpeech)
        XCTAssertTrue(commit.shouldCommit)
        XCTAssertEqual(commit.smartTurnProbe?.decision, "commit")
        XCTAssertEqual(commit.smartTurnProbe?.earlySteppedCommit, true)
        XCTAssertEqual(commit.smartTurnProbe?.trailingSilenceMs ?? -1, 220.0, accuracy: 0.1)
        XCTAssertEqual(commit.smartTurnProbe?.probability ?? -1, 0.92, accuracy: 1e-6)
        XCTAssertEqual(commit.endpointLatencyMs ?? -1, 227.5, accuracy: 0.1)
    }

    func testSteppedSmartTurnDoesNotCommitAt220To320msWhenProbIs080AndCommitsAtStandard360ms() {
        // 0.80 is above standard threshold (0.50) but strictly below early threshold (0.92).
        let predictor = SteppedSequencePredictor(responses: [0.80, 0.80], inferenceMs: 6.0)
        let cfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.02,
            speechStopThreshold: 0.01,
            silenceDurationMs: 600,
            minSpeechMs: 120,
            preRollChunks: 1,
            minOnsetFrames: 2,
            smartTurnProbeSilenceMs: 360,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200,
            minUtterancePeakRMS: 0.015,
            earlySmartTurnMinSilenceMs: 220,
            earlySmartTurnThreshold: 0.92
        )
        let vad = HybridVoiceActivityDetector(configuration: cfg, predictor: predictor)

        let speech = makeSinePCM16(durationMs: 20, targetRMS: 0.06)
        let floor = makeSinePCM16(durationMs: 20, targetRMS: 0.002)

        for _ in 0..<8 { _ = vad.process(speech) } // 160 ms speech

        // 20..340 ms (17 x 20 ms) -> early probe at 220 ms holds, never commits across 220..340 ms!
        var sawEarlyHoldAt220 = false
        for step in 1...17 {
            let ms = step * 20
            let d = vad.process(floor)
            XCTAssertFalse(d.shouldCommit, "prob=0.80 must NOT commit early at \(ms) ms")
            if ms == 220 {
                sawEarlyHoldAt220 = (d.smartTurnProbe?.decision == "hold" && d.smartTurnProbe?.earlySteppedCommit == false)
            }
        }
        XCTAssertTrue(sawEarlyHoldAt220, "Early probe at 220 ms should hold with earlySteppedCommit == false")
        XCTAssertEqual(predictor.callCount, 1)

        // 360 ms (18th 20 ms frame) -> standard Smart-Turn probe commits at 0.50 threshold with earlySteppedCommit == false!
        let standardCommit = vad.process(floor)
        XCTAssertEqual(predictor.callCount, 2)
        XCTAssertTrue(standardCommit.shouldCommit)
        XCTAssertEqual(standardCommit.smartTurnProbe?.decision, "commit")
        XCTAssertEqual(standardCommit.smartTurnProbe?.earlySteppedCommit, false)
        XCTAssertEqual(standardCommit.smartTurnProbe?.trailingSilenceMs ?? -1, 360.0, accuracy: 0.1)
    }

    func testDefault40msProductionCadenceHoldsAcrossCommaPausesAndCommitsAt400msEarlyOr480msStandard() {
        let speech = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // Case A: Natural intra-sentence punctuation pause (240..360 ms, e.g. comma/enumeration)
        // MUST NOT trigger early_stepped_commit or waste CoreML calls (shadow probes are opt-in),
        // and resuming speech keeps both clauses inside one single utterance!
        let commaPredictor = SteppedSequencePredictor(responses: [0.99], inferenceMs: 9.0)
        let commaVAD = HybridVoiceActivityDetector(configuration: .default, predictor: commaPredictor)
        for _ in 0..<4 { _ = commaVAD.process(speech) } // 160 ms clause 1
        for step in 1...9 {
            let d = commaVAD.process(floor) // 40..360 ms trailing silence
            XCTAssertFalse(d.shouldCommit, "Intra-sentence pause must NOT commit at \(step * 40) ms")
            XCTAssertNil(d.smartTurnProbe, "No early probe should fire during 40..360 ms comma pause")
            XCTAssertNil(d.smartTurnShadowProbe, "Shadow probes are opt-in by default")
            XCTAssertTrue(d.isSpeaking)
        }
        XCTAssertEqual(commaPredictor.callCount, 0)
        // Clause 2 resumes right after 360 ms comma pause -> stays one continuous utterance!
        for _ in 0..<4 {
            let d = commaVAD.process(speech)
            XCTAssertFalse(d.didStartSpeech, "Resuming after 360 ms pause must remain in the same utterance")
            XCTAssertFalse(d.shouldCommit)
        }
        // Genuine utterance end: 400 ms silence (10 x 40 ms >= 380 ms default) commits early with prob=0.99 >= 0.91!
        for _ in 0..<9 { XCTAssertFalse(commaVAD.process(floor).shouldCommit) } // 360 ms
        let endAfterComma = commaVAD.process(floor) // 400 ms
        XCTAssertEqual(commaPredictor.callCount, 1)
        XCTAssertTrue(endAfterComma.shouldCommit)
        XCTAssertEqual(endAfterComma.smartTurnProbe?.earlySteppedCommit, true)
        XCTAssertEqual(endAfterComma.smartTurnProbe?.trailingSilenceMs ?? -1, 400.0, accuracy: 0.1)

        // Case B: prob = 0.914 >= 0.91 commits early at 400 ms (10 x 40 ms) under default config.
        let fastPredictor = SteppedSequencePredictor(responses: [0.914], inferenceMs: 9.0)
        let fastVAD = HybridVoiceActivityDetector(configuration: .default, predictor: fastPredictor)
        for _ in 0..<4 { _ = fastVAD.process(speech) } // 160 ms speech
        for _ in 0..<9 { XCTAssertFalse(fastVAD.process(floor).shouldCommit) } // 360 ms
        let earlyDecision = fastVAD.process(floor) // 400 ms
        XCTAssertTrue(earlyDecision.shouldCommit)
        XCTAssertEqual(earlyDecision.smartTurnProbe?.earlySteppedCommit, true)
        XCTAssertEqual(earlyDecision.smartTurnProbe?.trailingSilenceMs ?? -1, 400.0, accuracy: 0.1)

        // Case C (PR #86 negative control): prob = 0.909 (and 0.80) holds at 400 ms, does NOT commit at 440 ms,
        // and commits at standard 480 ms (12 x 40 ms) with standard 0.50 threshold.
        for prob in [0.909, 0.80] {
            let standardPredictor = SteppedSequencePredictor(responses: [prob, prob], inferenceMs: 9.0)
            let standardVAD = HybridVoiceActivityDetector(configuration: .default, predictor: standardPredictor)
            for _ in 0..<4 { _ = standardVAD.process(speech) }
            for step in 1...11 {
                let d = standardVAD.process(floor)
                XCTAssertFalse(d.shouldCommit, "prob=\(prob) must not commit early at \(step * 40) ms")
            }
            let standardDecision = standardVAD.process(floor) // 480 ms
            XCTAssertEqual(standardPredictor.callCount, 2)
            XCTAssertTrue(standardDecision.shouldCommit)
            XCTAssertEqual(standardDecision.smartTurnProbe?.earlySteppedCommit, false)
            XCTAssertEqual(standardDecision.smartTurnProbe?.trailingSilenceMs ?? -1, 480.0, accuracy: 0.1)
        }

        // Case D: Hesitant mid-sentence pause (0.25 at 400 ms, 0.30 at 480 ms, 0.40 at 560 ms, 0.72 at 640 ms) is NOT prematurely cut.
        let hesitantPredictor = SteppedSequencePredictor(responses: [0.25, 0.30, 0.40, 0.72], inferenceMs: 9.0)
        let hesitantVAD = HybridVoiceActivityDetector(configuration: .default, predictor: hesitantPredictor)
        for _ in 0..<4 { _ = hesitantVAD.process(speech) }
        var hesitantCommitMs: Double?
        for step in 1...20 {
            let d = hesitantVAD.process(floor)
            if d.shouldCommit {
                hesitantCommitMs = Double(step * 40)
                XCTAssertEqual(d.smartTurnProbe?.earlySteppedCommit, false)
                break
            }
        }
        XCTAssertEqual(hesitantCommitMs, 640.0)
    }

    func testSteppedEarlyProbeRespectsNearFieldRMSFloorMinSpeechAndActiveTurnBargeInGuard() {
        // 1. Far-field / weak start (linear RMS = 0.012, above Mac mic floor 0.002 & neural onset floor 0.00975,
        //    strictly below minUtterancePeakRMS = 0.015) MUST NOT early-commit or early-clear at 380..440 ms!
        //    It defers to the standard >= 480 ms Smart-Turn probe so a quiet start isn't prematurely dropped.
        var probs: [Float?] = Array(repeating: 0.92, count: 4) // 160 ms speech (>= neuralMinSpeechMs 80 ms)
        probs.append(contentsOf: Array(repeating: 0.04, count: 12)) // 480 ms silence
        let silero = SteppedStubSpeechDetector(probabilities: probs)
        let highConfPredictor = SteppedSequencePredictor(responses: [0.98], inferenceMs: 5.0)
        let vad = HybridVoiceActivityDetector(
            configuration: .default,
            predictor: highConfPredictor,
            speechDetector: silero
        )

        let farFieldSpeech = makeSinePCM16(durationMs: 40, targetRMS: 0.012)
        let micFloor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        for _ in 0..<4 { _ = vad.process(farFieldSpeech) }
        // 40..440 ms (11 frames): MUST NOT early-clear or early-commit weak audio!
        for step in 1...11 {
            let d = vad.process(micFloor)
            XCTAssertFalse(d.didEndSpeech, "Weak audio must NOT end or early-clear at \(step * 40) ms")
            XCTAssertFalse(d.shouldCommit)
            XCTAssertFalse(d.shouldClearBuffer)
            XCTAssertTrue(d.isSpeaking)
        }
        XCTAssertEqual(highConfPredictor.callCount, 0, "Early probe should not waste inference on sub-threshold RMS")

        // 480 ms (12th frame): standard probe runs and rejects sustained far-field speech cleanly!
        let farFieldEnd = vad.process(micFloor)
        XCTAssertEqual(highConfPredictor.callCount, 1)
        XCTAssertTrue(farFieldEnd.didEndSpeech)
        XCTAssertFalse(farFieldEnd.shouldCommit, "Far-field speech must never commit at standard probe")
        XCTAssertTrue(farFieldEnd.shouldClearBuffer)
        XCTAssertTrue(farFieldEnd.rejectedAsFarField)
        XCTAssertEqual(farFieldEnd.smartTurnProbe?.earlySteppedCommit, false)

        // 1b. Quiet 160 ms start (0.012) -> 400 ms pause (NOT cleared!) -> user speaks louder (0.06) -> commits early cleanly!
        var contProbs: [Float?] = Array(repeating: 0.90, count: 4) // 160 ms quiet start
        contProbs.append(contentsOf: Array(repeating: 0.04, count: 10)) // 400 ms pause
        contProbs.append(contentsOf: Array(repeating: 0.95, count: 4)) // 160 ms loud continuation
        contProbs.append(contentsOf: Array(repeating: 0.04, count: 10)) // 400 ms final silence
        let contSilero = SteppedStubSpeechDetector(probabilities: contProbs)
        let contPredictor = SteppedSequencePredictor(responses: [0.96], inferenceMs: 5.0)
        let contVAD = HybridVoiceActivityDetector(
            configuration: .default,
            predictor: contPredictor,
            speechDetector: contSilero
        )
        let nearFieldSpeech = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        for _ in 0..<4 { _ = contVAD.process(farFieldSpeech) }
        for _ in 0..<10 {
            let d = contVAD.process(micFloor)
            XCTAssertTrue(d.isSpeaking, "Quiet start must remain active through 400 ms pause")
            XCTAssertFalse(d.shouldClearBuffer)
        }
        for _ in 0..<4 { _ = contVAD.process(nearFieldSpeech) }
        for _ in 0..<9 { XCTAssertFalse(contVAD.process(micFloor).shouldCommit) }
        let loudCommit = contVAD.process(micFloor)
        XCTAssertTrue(loudCommit.shouldCommit, "Utterance promoted to near-field RMS must commit early after continuation")
        XCTAssertEqual(loudCommit.smartTurnProbe?.earlySteppedCommit, true)

        // 2. Short burst below minSpeechMs (120 ms) never invokes Smart-Turn at 380..400 ms.
        let shortPredictor = SteppedSequencePredictor(responses: [0.99], inferenceMs: 5.0)
        let shortVAD = HybridVoiceActivityDetector(configuration: .default, predictor: shortPredictor)
        _ = shortVAD.process(nearFieldSpeech)
        _ = shortVAD.process(nearFieldSpeech) // 80 ms (< 120 ms minSpeechMs)
        for _ in 0..<15 { _ = shortVAD.process(micFloor) } // 600 ms silence
        XCTAssertEqual(shortPredictor.callCount, 0, "Short speech below minSpeechMs must never run early Smart-Turn")

        // 3. ActiveTurnBargeInGuard continues to block low-energy coworker speech while allowing near-field early-committed commands.
        let nearFieldMetrics = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.05, speechDurationMs: 160, frameCount: 4)
        let lowEnergyCoworkerMetrics = SpeechUtteranceMetrics(peakRMS: 0.018, meanRMS: 0.015, speechDurationMs: 400, frameCount: 10)
        XCTAssertEqual(
            ActiveTurnBargeInGuard.evaluate(transcript: "stop", utteranceMetrics: nearFieldMetrics),
            .allow(reason: "explicit_control_command")
        )
        XCTAssertEqual(
            ActiveTurnBargeInGuard.evaluate(transcript: "let us review the deployment schedule", utteranceMetrics: lowEnergyCoworkerMetrics),
            .ignore(reason: "low_energy_during_active_turn")
        )
    }

    func testEnvConfigEarlySmartTurnOverridesAndDisableFlag() async {
        let defaultEnv = EnvConfig(values: [:])
        XCTAssertEqual(defaultEnv.smartTurnProbeSilenceMs, 480)
        XCTAssertEqual(defaultEnv.smartTurnRecheckIntervalMs, 80)
        XCTAssertEqual(defaultEnv.smartTurnEarlyMinSilenceMs, 380)
        XCTAssertEqual(defaultEnv.smartTurnEarlyThreshold, 0.91, accuracy: 1e-9)
        XCTAssertEqual(defaultEnv.smartTurnShadowProbesEnabled, false)
        XCTAssertNil(defaultEnv.smartTurnProbeSilenceMsOverride)
        XCTAssertNil(defaultEnv.smartTurnRecheckIntervalMsOverride)
        XCTAssertNil(defaultEnv.smartTurnEarlyMinSilenceMsOverride)
        XCTAssertNil(defaultEnv.smartTurnEarlyThresholdOverride)
        XCTAssertNil(defaultEnv.smartTurnShadowProbesEnabledOverride)

        // All values strictly non-default so removal of any override plumbing fails this test.
        let customEnv = EnvConfig(values: [
            "SKYDIVE_SMART_TURN_PROBE_SILENCE_MS": "520",
            "SKYDIVE_SMART_TURN_RECHECK_INTERVAL_MS": "120",
            "SKYDIVE_SMART_TURN_EARLY_MIN_SILENCE_MS": "260",
            "SKYDIVE_SMART_TURN_EARLY_THRESHOLD": "0.96",
            "SKYDIVE_SMART_TURN_SHADOW_PROBES": "1"
        ])
        XCTAssertEqual(customEnv.smartTurnProbeSilenceMs, 520)
        XCTAssertEqual(customEnv.smartTurnRecheckIntervalMs, 120)
        XCTAssertEqual(customEnv.smartTurnEarlyMinSilenceMs, 260)
        XCTAssertEqual(customEnv.smartTurnEarlyThreshold, 0.96, accuracy: 1e-9)
        XCTAssertEqual(customEnv.smartTurnShadowProbesEnabled, true)

        let clientWithEnv = AzureTranscriptionClient(
            config: customEnv,
            configuration: AzureTranscriptionConfiguration(turnDetectionMode: .clientEnergyVAD),
            outboundSenderOverride: { _ in }
        )
        let resolvedCfg = await clientWithEnv.currentVADConfiguration()
        XCTAssertEqual(resolvedCfg.smartTurnProbeSilenceMs, 520)
        XCTAssertEqual(resolvedCfg.smartTurnRecheckIntervalMs, 120)
        XCTAssertEqual(resolvedCfg.earlySmartTurnMinSilenceMs, 260)
        XCTAssertEqual(resolvedCfg.earlySmartTurnThreshold, 0.96, accuracy: 1e-9)
        XCTAssertEqual(resolvedCfg.smartTurnShadowProbesEnabled, true)

        // Negative control: raising smartTurnThreshold above default early threshold (0.93 > 0.91)
        // must NOT swallow an explicit SKYDIVE_SMART_TURN_EARLY_THRESHOLD=0.99 env override!
        let highStdClient = AzureTranscriptionClient(
            config: EnvConfig(values: ["SKYDIVE_SMART_TURN_EARLY_THRESHOLD": "0.99"]),
            configuration: AzureTranscriptionConfiguration(
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: HybridVoiceActivityDetector.Configuration(smartTurnThreshold: 0.93)
            ),
            outboundSenderOverride: { _ in }
        )
        let highStdResolved = await highStdClient.currentVADConfiguration()
        XCTAssertEqual(highStdResolved.smartTurnThreshold, 0.93, accuracy: 1e-9)
        XCTAssertEqual(highStdResolved.earlySmartTurnThreshold, 0.99, accuracy: 1e-9)
        XCTAssertEqual(highStdResolved.effectiveEarlySmartTurnThreshold, 0.99, accuracy: 1e-9)

        // Env override below smartTurnThreshold still clamps safely to smartTurnThreshold (0.93).
        let clampedEnvClient = AzureTranscriptionClient(
            config: EnvConfig(values: ["SKYDIVE_SMART_TURN_EARLY_THRESHOLD": "0.80"]),
            configuration: AzureTranscriptionConfiguration(
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: HybridVoiceActivityDetector.Configuration(smartTurnThreshold: 0.93)
            ),
            outboundSenderOverride: { _ in }
        )
        let clampedResolved = await clampedEnvClient.currentVADConfiguration()
        XCTAssertEqual(clampedResolved.earlySmartTurnThreshold, 0.93, accuracy: 1e-9)

        // Explicit code-level earlySmartTurnThreshold beats env override.
        let explicitCodeClient = AzureTranscriptionClient(
            config: EnvConfig(values: ["SKYDIVE_SMART_TURN_EARLY_THRESHOLD": "0.99"]),
            configuration: AzureTranscriptionConfiguration(
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: HybridVoiceActivityDetector.Configuration(
                    smartTurnThreshold: 0.93,
                    earlySmartTurnThreshold: 0.95
                )
            ),
            outboundSenderOverride: { _ in }
        )
        let explicitResolved = await explicitCodeClient.currentVADConfiguration()
        XCTAssertEqual(explicitResolved.earlySmartTurnThreshold, 0.95, accuracy: 1e-9)

        let disabledEnv = EnvConfig(values: [
            "SKYDIVE_SMART_TURN_EARLY_MIN_SILENCE_MS": "off"
        ])
        XCTAssertEqual(disabledEnv.smartTurnEarlyMinSilenceMs, 0)
        let disabledClient = AzureTranscriptionClient(
            config: disabledEnv,
            configuration: AzureTranscriptionConfiguration(turnDetectionMode: .clientEnergyVAD),
            outboundSenderOverride: { _ in }
        )
        let disabledCfg = await disabledClient.currentVADConfiguration()
        XCTAssertFalse(disabledCfg.hasEarlySteppedProbe)
    }

    // MARK: - 2. Pure Partial ASR Shadow Evaluation Tests

    func testPartialASRShadowEvaluatorMatchingModifiedAndMissingCases() {
        // 1. Normalization ignores case, extra whitespace, and ASCII/CJK punctuation while preserving math/code symbols (+, -, $, %, #).
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("  Open   Safari! "), "open safari")
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("Open Safari."), "open safari")
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("don't stop..."), "dont stop")
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("打开日历，查看明天会议。"), "打开日历查看明天会议")
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("打开日历查看明天会议"), "打开日历查看明天会议")
        XCTAssertNotEqual(PartialASRShadowEvaluator.normalize("-5"), PartialASRShadowEvaluator.normalize("5"))
        XCTAssertNotEqual(PartialASRShadowEvaluator.normalize("C++"), PartialASRShadowEvaluator.normalize("C"))
        XCTAssertNotEqual(PartialASRShadowEvaluator.normalize("C#"), PartialASRShadowEvaluator.normalize("C"))
        XCTAssertNotEqual(PartialASRShadowEvaluator.normalize("$100"), PartialASRShadowEvaluator.normalize("100"))
        XCTAssertNotEqual(PartialASRShadowEvaluator.normalize("50%"), PartialASRShadowEvaluator.normalize("50"))
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("C++."), PartialASRShadowEvaluator.normalize("c++"))
        XCTAssertEqual(PartialASRShadowEvaluator.normalize("set volume to -5!"), PartialASRShadowEvaluator.normalize("set volume to -5"))

        // 2. Stable matching partial: exact_match == true, prefix_match == true, speculative_lead_ms from firstStablePartialAt.
        let matchingSnapshot = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 10.000,
            smartTurnCommitAt: 10.220,
            firstStablePartialAt: 10.160,
            partialTranscript: "  open   Safari "
        )
        let matchingEval = PartialASRShadowEvaluator.evaluate(
            snapshot: matchingSnapshot,
            finalTranscript: "Open Safari.",
            finalReceivedAt: 10.470
        )
        XCTAssertTrue(matchingEval.hadStablePartial)
        XCTAssertTrue(matchingEval.exactMatch)
        XCTAssertTrue(matchingEval.prefixMatch)
        XCTAssertEqual(matchingEval.commitToFinalMs ?? -1, 250.0, accuracy: 0.01)
        XCTAssertEqual(matchingEval.lastVoicedToFinalMs ?? -1, 470.0, accuracy: 0.01)
        XCTAssertEqual(matchingEval.speculativeLeadMs, 310.0, accuracy: 0.01)

        // 3. Final extends partial -> exact_match == false, prefix_match == true.
        let extendedEval = PartialASRShadowEvaluator.evaluate(
            snapshot: PartialASRShadowSnapshot(
                lastVoicedFrameAt: 20.000,
                smartTurnCommitAt: 20.240,
                firstStablePartialAt: 20.160,
                partialTranscript: "打开日历"
            ),
            finalTranscript: "打开日历，查看明天会议。",
            finalReceivedAt: 20.500
        )
        XCTAssertTrue(extendedEval.hadStablePartial)
        XCTAssertFalse(extendedEval.exactMatch)
        XCTAssertTrue(extendedEval.prefixMatch)
        XCTAssertEqual(extendedEval.speculativeLeadMs, 340.0, accuracy: 0.01)

        // 4. >= 80% shared normalized prefix when final slightly edits the tail -> prefix_match == true.
        let nearPrefixEval = PartialASRShadowEvaluator.evaluate(
            snapshot: PartialASRShadowSnapshot(
                lastVoicedFrameAt: 30.000,
                smartTurnCommitAt: 30.240,
                firstStablePartialAt: nil,
                partialTranscript: "open safari browser"
            ),
            finalTranscript: "open safari browse",
            finalReceivedAt: 30.490
        )
        XCTAssertFalse(nearPrefixEval.hadStablePartial)
        XCTAssertFalse(nearPrefixEval.exactMatch)
        XCTAssertTrue(nearPrefixEval.prefixMatch)
        // Without a stable partial, speculative_lead_ms falls back to commitAt -> finalReceivedAt.
        XCTAssertEqual(nearPrefixEval.speculativeLeadMs, 250.0, accuracy: 0.01)

        // 5. Substantially modified partial (< 80% prefix) -> exact_match == false, prefix_match == false.
        let modifiedEval = PartialASRShadowEvaluator.evaluate(
            snapshot: PartialASRShadowSnapshot(
                lastVoicedFrameAt: 40.000,
                smartTurnCommitAt: 40.240,
                firstStablePartialAt: 40.180,
                partialTranscript: "open chrome"
            ),
            finalTranscript: "close finder",
            finalReceivedAt: 40.540
        )
        XCTAssertTrue(modifiedEval.hadStablePartial)
        XCTAssertFalse(modifiedEval.exactMatch)
        XCTAssertFalse(modifiedEval.prefixMatch)
        XCTAssertEqual(modifiedEval.commitToFinalMs ?? -1, 300.0, accuracy: 0.01)
        XCTAssertEqual(modifiedEval.speculativeLeadMs, 360.0, accuracy: 0.01)

        // 6. Missing partial -> had_stable_partial == false, exact_match == false, prefix_match == false, speculative_lead_ms == 0.
        let missingEval = PartialASRShadowEvaluator.evaluate(
            snapshot: PartialASRShadowSnapshot(
                lastVoicedFrameAt: 50.000,
                smartTurnCommitAt: 50.220,
                firstStablePartialAt: nil,
                partialTranscript: nil
            ),
            finalTranscript: "Open Safari.",
            finalReceivedAt: 50.520
        )
        XCTAssertFalse(missingEval.hadStablePartial)
        XCTAssertFalse(missingEval.exactMatch)
        XCTAssertFalse(missingEval.prefixMatch)
        XCTAssertEqual(missingEval.commitToFinalMs ?? -1, 300.0, accuracy: 0.01)
        XCTAssertEqual(missingEval.lastVoicedToFinalMs ?? -1, 520.0, accuracy: 0.01)
        XCTAssertEqual(missingEval.speculativeLeadMs, 0.0, accuracy: 0.01)
    }

    // MARK: - 3. End-to-End AzureTranscriptionClient Telemetry (Stepped Smart-Turn + Partial ASR Shadow)

    func testAzureTranscriptionClientEmitsSteppedCommitAndPartialShadowTelemetryWithZeroExtraNetworkRequests() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-shadow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let box = SteppedOutboundAndEventBox()
        let clock = SteppedMockClock(start: 100.0)

        // Turn 1: early stepped commit at 400 ms (prob=0.95) with stable matching partial (>= 160 ms unchanged).
        // Turn 2: standard commit at 480 ms (prob=0.80 at 400 ms -> hold, prob=0.80 at 480 ms -> commit) with missing partial.
        // Turn 3: early stepped commit at 400 ms (prob=0.96) with modified partial.
        let predictor = SteppedSequencePredictor(responses: [0.95, 0.80, 0.80, 0.96], inferenceMs: 8.0)
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default
            ),
            outboundSenderOverride: { box.recordOutbound($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setEventHandler { box.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech40 = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // --- Turn 1: Stable matching partial + early stepped commit at 400 ms ---
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        // Last voiced frame at t = 100.160 s. Partial arrives right at t = 100.160 s.
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"  open Safari  "}"#)

        // 10 x 40 ms trailing silence:
        // - At 4th silence (t = 100.320, trailingSilence = 160 ms, unchanged = 160 ms) -> firstStablePartialAt = 100.320!
        // - At 10th silence (t = 100.560, trailingSilence = 400 ms) -> early stepped commit (smartTurnCommitAt = 100.560)!
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_t1"}"#)
        clock.advance(ms: 210) // t = 100.770 s
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_t1","transcript":"Open Safari."}"#)

        // --- Turn 2: Missing partial + standard commit at 480 ms (holds at 400 ms on prob=0.80) ---
        clock.advance(ms: 500)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        // Last voiced frame at t = 101.430 s. No partial arrives!
        // 12 x 40 ms = 480 ms silence -> commit at t = 101.910 s.
        for _ in 0..<12 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_t2"}"#)
        clock.advance(ms: 180) // t = 102.090 s
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_t2","transcript":"打开设置"}"#)

        // --- Turn 3: Modified late partial (< 160 ms unchanged before early commit) ---
        clock.advance(ms: 500)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        // 7 silence frames (280 ms), then partial arrives late (only 120 ms before 400 ms commit -> not stable!)
        for _ in 0..<7 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open chrome"}"#)
        for _ in 0..<3 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_t3"}"#)
        clock.advance(ms: 250)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_t3","transcript":"Close Finder."}"#)

        // Verify pure Shadow Mode: outbound WebSocket frames contain ONLY session.update, append, and 3 commits.
        let outbound = box.outboundTypes
        XCTAssertEqual(outbound.filter { $0 == "input_audio_buffer.commit" }.count, 3)
        XCTAssertTrue(outbound.allSatisfy {
            $0 == "session.update" || $0 == "input_audio_buffer.append" || $0 == "input_audio_buffer.commit"
        })

        // Inspect logged telemetry records
        let records = try readTelemetryRecords(in: tmpDir)

        // 1. Check `smart_turn.probe` telemetry fields (shadow probes disabled by default -> zero smart_turn.shadow records)
        let probes = records.filter { ($0["name"] as? String) == "smart_turn.probe" }
        XCTAssertEqual(probes.count, 4)
        XCTAssertTrue(records.filter { ($0["name"] as? String) == "smart_turn.shadow" }.isEmpty)
        XCTAssertEqual(probes[0]["early_stepped_commit"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(probes[0]["smart_turn_prob"] as? Double), 0.95, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(probes[0]["trailing_silence_ms"] as? Double), 400.0, accuracy: 0.1)

        XCTAssertEqual(probes[1]["decision"] as? String, "hold")
        XCTAssertEqual(probes[1]["early_stepped_commit"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(probes[1]["smart_turn_prob"] as? Double), 0.80, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(probes[1]["trailing_silence_ms"] as? Double), 400.0, accuracy: 0.1)

        XCTAssertEqual(probes[2]["decision"] as? String, "commit")
        XCTAssertEqual(probes[2]["early_stepped_commit"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(probes[2]["trailing_silence_ms"] as? Double), 480.0, accuracy: 0.1)

        // 2. Check `vad.utterance_metrics` turn-end telemetry fields
        let turnMetrics = records.filter { ($0["name"] as? String) == "vad.utterance_metrics" }
        XCTAssertEqual(turnMetrics.count, 3)
        XCTAssertEqual(turnMetrics[0]["early_stepped_commit"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(turnMetrics[0]["smart_turn_prob"] as? Double), 0.95, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(turnMetrics[0]["trailing_silence_ms"] as? Double), 400.0, accuracy: 0.1)

        XCTAssertEqual(turnMetrics[1]["early_stepped_commit"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(turnMetrics[1]["smart_turn_prob"] as? Double), 0.80, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(turnMetrics[1]["trailing_silence_ms"] as? Double), 480.0, accuracy: 0.1)

        XCTAssertEqual(turnMetrics[2]["early_stepped_commit"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(turnMetrics[2]["smart_turn_prob"] as? Double), 0.96, accuracy: 1e-4)

        // 3. Check `voice.partial_shadow_eval` telemetry across all 3 turns
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 3)

        // Turn 1: stable matching partial (firstStablePartialAt = 100.320, commit = 100.560, final = 100.770, lastVoiced = 100.160)
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["prefix_match"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["commit_to_final_ms"] as? Double), 210.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["last_voiced_to_final_ms"] as? Double), 610.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["speculative_lead_ms"] as? Double), 450.0, accuracy: 0.5)

        // Turn 2: missing partial (lastVoiced = 101.430, commit = 101.910, final = 102.090)
        XCTAssertEqual(shadowEvals[1]["had_stable_partial"] as? Bool, false)
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[1]["prefix_match"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["commit_to_final_ms"] as? Double), 180.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["last_voiced_to_final_ms"] as? Double), 660.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["speculative_lead_ms"] as? Double), 0.0, accuracy: 0.5)

        // Turn 3: late modified partial (not stable -> lead falls back to commit_to_final_ms = 250 ms)
        XCTAssertEqual(shadowEvals[2]["had_stable_partial"] as? Bool, false)
        XCTAssertEqual(shadowEvals[2]["exact_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[2]["prefix_match"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[2]["commit_to_final_ms"] as? Double), 250.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[2]["last_voiced_to_final_ms"] as? Double), 650.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[2]["speculative_lead_ms"] as? Double), 250.0, accuracy: 0.5)
    }

    func testSpeechResumptionClearsMidSentencePartialStabilityAndOverlappingTurnsStayIsolated() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-overlap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 200.0)

        // Turn 1: mid-sentence pause -> early probe holds (0.20) -> resumes speaking -> finishes & commits early (0.95).
        // Turn 2: starts & commits early (0.96) BEFORE Turn 1's `completed` arrives!
        let predictor = SteppedSequencePredictor(responses: [0.20, 0.95, 0.96], inferenceMs: 5.0)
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

        // Turn 1 part 1: 160 ms speech + partial "open" + 400 ms pause (stabilizes at 160 ms, holds at 400 ms with prob 0.20)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }

        // User resumes speaking "safari" -> clears mid-sentence stability!
        for _ in 0..<3 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        // Final voiced frame of Turn 1 is at t = 200.680 s. Partial updates to "open safari".
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open safari"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        // Turn 1 commits at t = 201.080 s (firstStablePartialAt = 200.840 s, NOT the stale mid-sentence 200.320 s!).
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u1"}"#)

        // Turn 2 starts & commits BEFORE Turn 1 completes!
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"打开日历"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        // Turn 2 commits at t = 201.640 s (firstStablePartialAt = 201.400 s).
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u2"}"#)

        // Turn 1 completes at t = 201.740 s (commit_to_final = 660 ms, lead = 900 ms, exact_match = true).
        clock.advance(ms: 100)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u1","transcript":"Open Safari."}"#)

        // Turn 2 completes at t = 201.840 s (commit_to_final = 200 ms, lead = 440 ms, exact_match = true).
        clock.advance(ms: 100)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u2","transcript":"打开日历。"}"#)

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 2)

        // Turn 1 must use post-resumption timestamps (lead = 900 ms, NOT stale 1420 ms from mid-sentence pause!)
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["exact_match"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["commit_to_final_ms"] as? Double), 660.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["last_voiced_to_final_ms"] as? Double), 1060.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["speculative_lead_ms"] as? Double), 900.0, accuracy: 0.5)

        // Turn 2 must match its own pre-commit snapshot independently
        XCTAssertEqual(shadowEvals[1]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["commit_to_final_ms"] as? Double), 200.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["last_voiced_to_final_ms"] as? Double), 600.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["speculative_lead_ms"] as? Double), 440.0, accuracy: 0.5)
    }

    func testStaleCommittedItemIDPartialNeverContaminatesNextUtteranceShadowState() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-stale-id-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 300.0)
        let predictor = SteppedSequencePredictor(responses: [0.95, 0.96], inferenceMs: 5.0)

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

        // Utterance 1 commits as item_1
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","transcript":"first turn"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_1"}"#)

        // Utterance 2 starts speaking; receives its own delta + intermediate AND stale late intermediate/delta carrying item_1!
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"open"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":" safari"}"#)
        // Late stale partials for committed item_1 must NOT pollute Utterance 2's activeShadow!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","intermediate":"stale first turn override"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":" corrupted"}"#)

        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_2"}"#)

        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"First turn."}"#)
        clock.advance(ms: 50)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"Open Safari."}"#)

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 2)
        // Utterance 2 preserved delta("open") + intermediate(" safari") and ignored stale item_1 events!
        XCTAssertEqual(shadowEvals[1]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["stable_partial_revised"] as? Bool, false)
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["prefix_match"] as? Bool, true)
    }

    func testServerVADOverlappingCompletedDoesNotClearActiveSpeechOrTriggerDormancy() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-servervad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 400.0)

        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .azureSpeechStreaming,
                turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200),
                idleDormancySeconds: 0.12
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        // U1 speaks and stops
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        clock.advance(ms: 100)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"hello"}"#)
        clock.advance(ms: 200)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"srv_1"}"#)

        // U2 begins speaking BEFORE U1's completed transcript arrives
        clock.advance(ms: 40)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)

        // U1's completed arrives mid-U2: must NOT clear serverVADSpeechActive or arm idle dormancy!
        clock.advance(ms: 40)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"srv_1","transcript":"Hello."}"#)

        // Wait longer than idleDormancySeconds (120 ms) while U2 is still active -> must remain .ready!
        try await Task.sleep(nanoseconds: 180_000_000)
        let stateDuringU2 = await client.currentHandshakeState()
        XCTAssertEqual(stateDuringU2, .ready, "Overlapping U1 completed must not clear serverVADSpeechActive or enter dormancy during U2")

        // U2 partial arrives AFTER U1 completed -> must still be tracked into U2's activeShadow!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open safari"}"#)
        clock.advance(ms: 200)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"srv_2"}"#)
        clock.advance(ms: 160)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"srv_2","transcript":"Open Safari."}"#)

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 2)
        XCTAssertEqual(shadowEvals[1]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[1]["commit_to_final_ms"] as? Double), 160.0, accuracy: 0.5)
    }

    func testLockedStablePartialRevisedBeforeCommitPreservesFirstSnapshotAndFlagsStablePartialRevised() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-revised-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 500.0)
        let predictor = SteppedSequencePredictor(responses: [0.95], inferenceMs: 6.0)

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
        // Last voiced at t = 500.160. Partial "open chrome" arrives at t = 500.160.
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open chrome"}"#)

        // 4 x 40 ms = 160 ms silence -> locks firstStablePartialAt = 500.320, stablePartialText = "open chrome"!
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }

        // At 200 ms silence (still before 400 ms early commit), ASR revises partial to "open safari"!
        clock.advance(ms: 40)
        await client.appendAudioPCM16(floor40)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"open safari"}"#)

        // Remaining 5 silence frames -> 10th silence frame (400 ms, t = 500.560) -> early commit!
        for _ in 0..<5 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_rev"}"#)

        // Final "Open Safari." arrives at t = 500.780.
        clock.advance(ms: 220)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_rev","transcript":"Open Safari."}"#)

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 1)
        // Must preserve locked snapshot ("open chrome" at 500.320) -> zero survivor bias!
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["stable_partial_revised"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["exact_match"] as? Bool, false, "Must evaluate against locked first stable partial ('open chrome'), not post-revision text")
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["commit_to_final_ms"] as? Double), 220.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["speculative_lead_ms"] as? Double), 460.0, accuracy: 0.5)
    }

    func testFailedEventWithUnboundItemIDPreservesPendingCommitQueueAlignment() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft1-failed-fifo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 600.0)
        let predictor = SteppedSequencePredictor(responses: [0.95, 0.96], inferenceMs: 5.0)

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

        // Turn 1 commits, then fails with an unbound item_id (no prior input_audio_buffer.committed)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"wrong turn"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_unbound_fail","error":{"code":"transcription_failed","message":"Failed"}}"#)

        // Turn 2 commits normally and must bind to its OWN shadow snapshot (NOT Turn 1's)!
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"C++ -5"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_good_2"}"#)
        clock.advance(ms: 190)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_good_2","transcript":"C++ -5."}"#)

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 1)
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["exact_match"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[0]["commit_to_final_ms"] as? Double), 190.0, accuracy: 0.5)
    }

    func testVoiceLiveIntermediateWireFieldAndTwoBufferShadowTracker() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-voicelive-intermediate-shadow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let box = SteppedOutboundAndEventBox()
        let clock = SteppedMockClock(start: 700.0)
        let predictor = SteppedSequencePredictor(responses: [0.95, 0.95, 0.95, 0.95, 0.95], inferenceMs: 5.0)

        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default
            ),
            outboundSenderOverride: { box.recordOutbound($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setEventHandler { box.recordEvent($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech40 = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // Turn 1: Exact Voice Live v1 server-wire `intermediate` field (NO `transcript` key)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","intermediate":"打开日历"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_1"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"打开日历"}"#)

        // Turn 2: delta("打开") + intermediate("日历") -> "打开日历"
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"打开"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":"日历"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_2"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"打开日历。"}"#)

        // Turn 3: delta("打开") + intermediate("日历") + intermediate("") -> clears suffix back to "打开"
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_3","delta":"打开"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_3","intermediate":"日历"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_3","intermediate":""}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_3"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_3","transcript":"打开"}"#)

        // Turn 4: intermediate("open saf") -> delta("open") -> intermediate(" safari") -> intermediate(" settings") => "open settings"
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_4","intermediate":"open saf"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_4","delta":"open"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_4","intermediate":" safari"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_4","intermediate":" settings"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_4"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_4","transcript":"Open settings."}"#)

        // Turn 5: sole intermediate retracted via "" leaves no stale hypothesis
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_5","intermediate":"noise"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_5","intermediate":""}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_5"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_5","transcript":"打开终端"}"#)

        // Verify emitted `.intermediateHypothesis` included "打开日历" and ""
        let intermediates = box.events.compactMap { event -> String? in
            if case .intermediateHypothesis(let text, _, _) = event { return text }
            return nil
        }
        XCTAssertEqual(intermediates, ["打开日历", "日历", "日历", "", "open saf", " safari", " settings", "noise", ""])

        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 5)

        // Turn 1: wire `intermediate: "打开日历"` matched final
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["prefix_match"] as? Bool, true)

        // Turn 2: delta("打开") + intermediate("日历") -> "打开日历"
        XCTAssertEqual(shadowEvals[1]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["prefix_match"] as? Bool, true)

        // Turn 3: delta("打开") + intermediate("日历") + intermediate("") -> "打开"
        XCTAssertEqual(shadowEvals[2]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[2]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[2]["prefix_match"] as? Bool, true)

        // Turn 4: delta("open") + intermediate(" safari") -> intermediate(" settings") -> "open settings"
        XCTAssertEqual(shadowEvals[3]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[3]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[3]["prefix_match"] as? Bool, true)

        // Turn 5: sole intermediate retracted via "" -> no partial at commit
        XCTAssertEqual(shadowEvals[4]["had_stable_partial"] as? Bool, false)
        XCTAssertEqual(shadowEvals[4]["exact_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[4]["prefix_match"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(shadowEvals[4]["speculative_lead_ms"] as? Double), 0.0, accuracy: 0.01)
    }

    // MARK: - 4. TTFT-4.1 Dual-Candidate Strict Shadow & `strict_diff_kind` Classification

    func testDualCandidateStrictShadowEvaluatorCoversAll9StrictDiffKindsAndEmptyStrictKeys() {
        // Verify all 9 pure structural strict_diff_kind cases deterministically and confirm strictPromotionKey was NOT relaxed.
        let strictMatchCases: [(String, String, PartialASRStrictDiffKind)] = [
            ("打开日历", "打开日历", .identical),
            ("  Open Safari ", "Open Safari", .outerWhitespace),
            ("打开日历", "打开日历。", .trailingPunctuation),
            ("  Open Safari ", "Open Safari.", .trailingPunctuation),
        ]
        for (partial, final, expectedKind) in strictMatchCases {
            XCTAssertTrue(
                PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: partial, final: final),
                "Expected strict match for '\(partial)' vs '\(final)'"
            )
            XCTAssertEqual(
                PartialASRShadowEvaluator.classifyStrictDiff(partial: partial, final: final),
                expectedKind,
                "Unexpected strict_diff_kind for '\(partial)' vs '\(final)'"
            )
        }

        let strictRejectCases: [(String, String, PartialASRStrictDiffKind)] = [
            ("输入 A/B", "输入 A.B", .internalPunctuation),
            ("输入 1.5", "输入 1/5", .internalPunctuation),
            ("打开日历，查看明天", "打开日历查看明天", .internalPunctuation),
            ("don't click", "dont click", .internalPunctuation),
            ("打开 日历", "打开日历", .internalWhitespace),
            ("open  safari", "open safari", .internalWhitespace),
            ("open safari", "Open Safari.", .caseOnly),
            ("type Hello", "type HELLO!", .caseOnly),
            ("打开日历", "打开日历，查看明天会议。", .tailAppend),
            ("看一下", "看一下日历", .tailAppend),
            ("打开日历查看明天", "打开日历。", .tailDelete),
            ("C++", "C", .tailDelete),
            ("设置音量 -5", "设置音量 5", .lexicalRewrite),
            ("分别打开", "分开打开", .lexicalRewrite),
            ("打开日历", "不要打开日历", .lexicalRewrite),
            ("打开日历", "打开备忘录", .lexicalRewrite),
            ("open chrome", "close finder", .lexicalRewrite),
        ]
        var seenKinds: Set<PartialASRStrictDiffKind> = Set(strictMatchCases.map(\.2))
        for (partial, final, expectedKind) in strictRejectCases {
            XCTAssertFalse(
                PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: partial, final: final),
                "strictPromotionKey must NEVER relax and accept '\(partial)' vs '\(final)'"
            )
            let actual = PartialASRShadowEvaluator.classifyStrictDiff(partial: partial, final: final)
            XCTAssertEqual(actual, expectedKind, "Unexpected strict_diff_kind for '\(partial)' vs '\(final)'")
            if let actual { seenKinds.insert(actual) }
        }
        XCTAssertEqual(seenKinds, Set(PartialASRStrictDiffKind.allCases), "Every one of the 9 structural strict_diff_kind cases must be verified")
        // Punctuation-only / empty strict keys MUST return nil (never `.identical` while strict match is false!).
        XCTAssertFalse(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "。", final: "。"))
        XCTAssertNil(PartialASRShadowEvaluator.classifyStrictDiff(partial: "。", final: "。"))
        XCTAssertNil(PartialASRShadowEvaluator.classifyStrictDiff(partial: "   ", final: "Open Safari"))

        // Dual-candidate Case A: first_stable_partial missed (`tail_append`), stopped_latest_partial HIT (`trailing_punctuation`).
        let improvedAtStop = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 10.0,
            smartTurnCommitAt: 10.40,
            firstStablePartialAt: 10.16,
            firstStablePartial: "打开日",
            stoppedLatestPartial: "打开日历",
            stablePartialRevised: true
        )
        let evalA = PartialASRShadowEvaluator.evaluate(
            snapshot: improvedAtStop,
            finalTranscript: "打开日历。",
            finalReceivedAt: 10.65
        )
        XCTAssertTrue(evalA.hadStablePartial)
        XCTAssertTrue(evalA.hadStoppedPartial)
        XCTAssertFalse(evalA.stableStrictMatch)
        XCTAssertTrue(evalA.stoppedStrictMatch)
        XCTAssertEqual(evalA.stableStrictDiffKind, .tailAppend)
        XCTAssertEqual(evalA.stoppedStrictDiffKind, .trailingPunctuation)
        XCTAssertEqual(evalA.strictDiffKind, .trailingPunctuation)
        XCTAssertEqual(evalA.firstStablePartialChars, 3)
        XCTAssertEqual(evalA.stoppedLatestPartialChars, 4)
        XCTAssertEqual(evalA.finalChars, 5)

        // Dual-candidate Case B: first_stable_partial HIT (`trailing_punctuation`), stopped_latest_partial regressed (`tail_delete`).
        let regressedAtStop = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 20.0,
            smartTurnCommitAt: 20.40,
            firstStablePartialAt: 20.16,
            firstStablePartial: "打开日历",
            stoppedLatestPartial: "打开日历啊",
            stablePartialRevised: true
        )
        let evalB = PartialASRShadowEvaluator.evaluate(
            snapshot: regressedAtStop,
            finalTranscript: "打开日历。",
            finalReceivedAt: 20.65
        )
        XCTAssertTrue(evalB.stableStrictMatch)
        XCTAssertFalse(evalB.stoppedStrictMatch)
        XCTAssertEqual(evalB.stableStrictDiffKind, .trailingPunctuation)
        XCTAssertEqual(evalB.stoppedStrictDiffKind, .tailDelete)
        XCTAssertEqual(evalB.strictDiffKind, .tailDelete)

        // Dual-candidate Case C: retracted to nil at commit -> hadStoppedPartial == false, falls back strictDiffKind to stable candidate.
        let retractedAtStop = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 30.0,
            smartTurnCommitAt: 30.40,
            firstStablePartialAt: 30.16,
            firstStablePartial: "open safari",
            stoppedLatestPartial: nil,
            stablePartialRevised: true
        )
        let evalC = PartialASRShadowEvaluator.evaluate(
            snapshot: retractedAtStop,
            finalTranscript: "Open Safari.",
            finalReceivedAt: 30.65
        )
        XCTAssertTrue(evalC.hadStablePartial)
        XCTAssertFalse(evalC.hadStoppedPartial)
        XCTAssertFalse(evalC.stableStrictMatch)
        XCTAssertFalse(evalC.stoppedStrictMatch)
        XCTAssertEqual(evalC.stableStrictDiffKind, .caseOnly)
        XCTAssertNil(evalC.stoppedStrictDiffKind)
        XCTAssertEqual(evalC.strictDiffKind, .caseOnly)
        XCTAssertEqual(evalC.stoppedLatestPartialChars, 0)
    }

    func testAzureTranscriptionClientEmitsDualCandidateStrictShadowTelemetryWithoutLeakingRawText() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ttft41-dual-shadow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true, keepTextOverride: false)
        let clock = SteppedMockClock(start: 800.0)
        let predictor = SteppedSequencePredictor(responses: [0.95, 0.95, 0.95], inferenceMs: 5.0)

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

        // Turn 1: Stabilizes at 160 ms on "打开日", then refines before 400 ms commit to "打开日历"; Final is "打开日历。".
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"dual_1","intermediate":"打开日"}"#)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"dual_1","intermediate":"打开日历"}"#)
        for _ in 0..<6 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"dual_1"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"dual_1","transcript":"打开日历。"}"#)

        // Turn 2: Case-only divergence ("open safari" vs "Open Safari.") -> legacy exact_match=true, BOTH strict matches=false (case_only)!
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"dual_2","intermediate":"open safari"}"#)
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"dual_2"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"dual_2","transcript":"Open Safari."}"#)

        // Turn 3: No stable partial (arrives at 320 ms silence), commit partial is "不要删除", Final is "删除" -> negation_changed!
        clock.advance(ms: 200)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<8 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"dual_3","intermediate":"不要删除"}"#)
        for _ in 0..<2 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"dual_3"}"#)
        clock.advance(ms: 150)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"dual_3","transcript":"删除"}"#)

        telemetry.flush()
        let records = try readTelemetryRecords(in: tmpDir)
        let shadowEvals = records.filter { ($0["name"] as? String) == "voice.partial_shadow_eval" }
        XCTAssertEqual(shadowEvals.count, 3)

        // Turn 1: stable_strict_match=false (tail_append) vs stopped_strict_match=true (trailing_punctuation)
        XCTAssertEqual(shadowEvals[0]["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["had_stopped_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["stable_strict_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[0]["stopped_strict_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[0]["stable_strict_diff_kind"] as? String, "tail_append")
        XCTAssertEqual(shadowEvals[0]["stopped_strict_diff_kind"] as? String, "trailing_punctuation")
        XCTAssertEqual(shadowEvals[0]["strict_diff_kind"] as? String, "trailing_punctuation")
        XCTAssertEqual(shadowEvals[0]["first_stable_partial_chars"] as? Int, 3)
        XCTAssertEqual(shadowEvals[0]["stopped_latest_partial_chars"] as? Int, 4)
        XCTAssertEqual(shadowEvals[0]["final_chars"] as? Int, 5)

        // Turn 2: case_only
        XCTAssertEqual(shadowEvals[1]["exact_match"] as? Bool, true)
        XCTAssertEqual(shadowEvals[1]["stable_strict_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[1]["stopped_strict_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[1]["stable_strict_diff_kind"] as? String, "case_only")
        XCTAssertEqual(shadowEvals[1]["stopped_strict_diff_kind"] as? String, "case_only")
        XCTAssertEqual(shadowEvals[1]["strict_diff_kind"] as? String, "case_only")

        // Turn 3: no stable partial, stopped candidate is lexical_rewrite
        XCTAssertEqual(shadowEvals[2]["had_stable_partial"] as? Bool, false)
        XCTAssertEqual(shadowEvals[2]["had_stopped_partial"] as? Bool, true)
        XCTAssertEqual(shadowEvals[2]["stable_strict_match"] as? Bool, false)
        XCTAssertEqual(shadowEvals[2]["stopped_strict_match"] as? Bool, false)
        XCTAssertNil(shadowEvals[2]["stable_strict_diff_kind"])
        XCTAssertEqual(shadowEvals[2]["stopped_strict_diff_kind"] as? String, "lexical_rewrite")
        XCTAssertEqual(shadowEvals[2]["strict_diff_kind"] as? String, "lexical_rewrite")
        XCTAssertEqual(shadowEvals[2]["first_stable_partial_chars"] as? Int, 0)
        XCTAssertEqual(shadowEvals[2]["stopped_latest_partial_chars"] as? Int, 4)
        XCTAssertEqual(shadowEvals[2]["final_chars"] as? Int, 2)

        // Privacy boundary: raw transcript text must NEVER appear in shadow telemetry records.
        let serializedShadow = try shadowEvals.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }.joined(separator: "\n")
        for sensitive in ["打开日", "打开日历", "open safari", "Open Safari", "不要删除", "删除"] {
            XCTAssertFalse(serializedShadow.contains(sensitive), "Shadow telemetry must never leak raw text '\(sensitive)'")
        }
    }

    // MARK: - 5. Calibrated 2-Step Smart-Turn Curve (400ms@0.91, 480ms@0.50, 80ms Recheck, Opt-In 240/320ms Shadow)

    func testEarlySmartTurn400msExact091BoundaryCommitsAt0914AndHolds0909And080Through440msUntil480ms() {
        let speech = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // 1. prob = 0.914 >= 0.91 -> commits early at 400 ms (zero shadow overhead by default).
        let abovePredictor = SteppedSequencePredictor(responses: [0.914], inferenceMs: 6.5)
        let aboveVAD = HybridVoiceActivityDetector(configuration: .default, predictor: abovePredictor)
        for _ in 0..<4 { _ = aboveVAD.process(speech) }
        for _ in 0..<9 { XCTAssertFalse(aboveVAD.process(floor).shouldCommit) } // 40..360 ms
        XCTAssertEqual(abovePredictor.callCount, 0)
        let aboveDecision = aboveVAD.process(floor) // 400 ms
        XCTAssertEqual(abovePredictor.callCount, 1)
        XCTAssertTrue(aboveDecision.shouldCommit)
        XCTAssertEqual(aboveDecision.smartTurnProbe?.decision, "commit")
        XCTAssertEqual(aboveDecision.smartTurnProbe?.earlySteppedCommit, true)
        XCTAssertEqual(aboveDecision.smartTurnProbe?.trailingSilenceMs ?? -1, 400.0, accuracy: 0.1)
        XCTAssertEqual(aboveDecision.smartTurnProbe?.probability ?? -1, 0.914, accuracy: 1e-6)

        // 2. Exact boundary prob = 0.91 -> commits early at 400 ms.
        let exactPredictor = SteppedSequencePredictor(responses: [0.91], inferenceMs: 6.5)
        let exactVAD = HybridVoiceActivityDetector(configuration: .default, predictor: exactPredictor)
        for _ in 0..<4 { _ = exactVAD.process(speech) }
        for _ in 0..<9 { XCTAssertFalse(exactVAD.process(floor).shouldCommit) }
        let exactDecision = exactVAD.process(floor) // 400 ms
        XCTAssertTrue(exactDecision.shouldCommit)
        XCTAssertEqual(exactDecision.smartTurnProbe?.earlySteppedCommit, true)

        // 3. Exact negative controls: prob = 0.909 and prob = 0.80 hold at 400 ms AND 440 ms (preserving PR #86
        //    440..560 ms mid-sentence pause protection) and commit cleanly at standard 480 ms (>= 0.50).
        for holdProb in [0.909, 0.80] {
            let belowPredictor = SteppedSequencePredictor(responses: [holdProb, holdProb], inferenceMs: 6.5)
            let belowVAD = HybridVoiceActivityDetector(configuration: .default, predictor: belowPredictor)
            for _ in 0..<4 { _ = belowVAD.process(speech) }
            for _ in 0..<9 { XCTAssertFalse(belowVAD.process(floor).shouldCommit) } // 40..360 ms
            let at400 = belowVAD.process(floor) // 400 ms -> hold
            XCTAssertFalse(at400.shouldCommit)
            XCTAssertTrue(at400.isSpeaking)
            XCTAssertEqual(at400.smartTurnProbe?.decision, "hold")
            XCTAssertEqual(at400.smartTurnProbe?.earlySteppedCommit, false)
            XCTAssertEqual(at400.smartTurnProbe?.trailingSilenceMs ?? -1, 400.0, accuracy: 0.1)
            XCTAssertEqual(at400.smartTurnProbe?.probability ?? -1, holdProb, accuracy: 1e-6)

            let at440 = belowVAD.process(floor) // 440 ms -> must NOT probe or commit!
            XCTAssertFalse(at440.shouldCommit, "prob=\(holdProb) must hold through 440 ms until 480 ms")
            XCTAssertNil(at440.smartTurnProbe)
            XCTAssertEqual(belowPredictor.callCount, 1)

            let at480 = belowVAD.process(floor) // 480 ms -> standard commit
            XCTAssertEqual(belowPredictor.callCount, 2)
            XCTAssertTrue(at480.shouldCommit)
            XCTAssertEqual(at480.smartTurnProbe?.decision, "commit")
            XCTAssertEqual(at480.smartTurnProbe?.earlySteppedCommit, false)
            XCTAssertEqual(at480.smartTurnProbe?.trailingSilenceMs ?? -1, 480.0, accuracy: 0.1)
        }
    }

    func testPost480msRecheckFiresAt80msStepsInsteadOf160ms() {
        let speech = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // 1. Always incomplete (0.30 < 0.50): probes fire at 400, 480, then every 80 ms (560, 640, ..., 1120),
        //    and max_silence_commit triggers at 1200 ms.
        let incompletePredictor = SteppedSequencePredictor(responses: [], fallback: 0.30, inferenceMs: 4.0)
        let vad = HybridVoiceActivityDetector(configuration: .default, predictor: incompletePredictor)
        for _ in 0..<4 { _ = vad.process(speech) }

        var holdTimestamps: [Double] = []
        var commitAtMs: Double?
        var finalDecision: String?
        for step in 1...35 {
            let ms = Double(step * 40)
            let d = vad.process(floor)
            if let probe = d.smartTurnProbe {
                if probe.decision == "hold" {
                    holdTimestamps.append(probe.trailingSilenceMs)
                }
                if d.shouldCommit {
                    commitAtMs = ms
                    finalDecision = probe.decision
                    break
                }
            }
        }
        XCTAssertEqual(
            holdTimestamps,
            [400.0, 480.0, 560.0, 640.0, 720.0, 800.0, 880.0, 960.0, 1040.0, 1120.0]
        )
        XCTAssertEqual(commitAtMs, 1200.0)
        XCTAssertEqual(finalDecision, "max_silence_commit")

        // 2. Probability flipping >= 0.50 right after 480 ms commits at 560 ms (80 ms recheck, NOT 640 ms).
        let flipPredictor = SteppedSequencePredictor(
            responses: [0.30, 0.40, 0.62], // 400 hold, 480 hold, 560 commit
            inferenceMs: 4.0
        )
        let flipVAD = HybridVoiceActivityDetector(configuration: .default, predictor: flipPredictor)
        for _ in 0..<4 { _ = flipVAD.process(speech) }
        var flipCommitMs: Double?
        for step in 1...20 {
            let d = flipVAD.process(floor)
            if d.shouldCommit {
                flipCommitMs = Double(step * 40)
                XCTAssertEqual(d.smartTurnProbe?.earlySteppedCommit, false)
                XCTAssertEqual(d.smartTurnProbe?.trailingSilenceMs ?? -1, 560.0, accuracy: 0.1)
                break
            }
        }
        XCTAssertEqual(flipCommitMs, 560.0)
    }

    func testOptInPassiveShadowProbesAt240msAnd320msEmitSingleEventWithTimingNilFailureAndExplicitCommitExtraction() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-shadow-240-320-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "SKYDIVE_SMART_TURN_SHADOW_PROBES": "1",
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let box = SteppedOutboundAndEventBox()
        let clock = SteppedMockClock(start: 900.0)

        // Streak 1 (mid-sentence pause, 360 ms): 240 ms shadow = 0.99, 320 ms shadow = 0.99 -> MUST NEVER COMMIT!
        // Streak 2 (genuine utterance end, 400 ms): 240 ms shadow = 0.87, 320 ms shadow = 0.93, 400 ms commit = 0.96.
        // Streak 3 (inference nil failure at 240 & 320 ms, commit at 400 ms = 0.95): still emits smart_turn.shadow with actual_ms!
        // Streak 4 (explicit commitAudioBuffer() at 360 ms after 240 & 320 ms shadows = 0.71, 0.82): extracts & emits smart_turn.shadow!
        let predictor = SteppedSequencePredictor(
            responses: [0.99, 0.99, 0.87, 0.93, 0.96, nil, nil, 0.95, 0.71, 0.82],
            inferenceMs: 2.5
        )
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default
            ),
            outboundSenderOverride: { box.recordOutbound($0) },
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

        // --- Utterance 1: Clause 1 + 360 ms pause (shadows 0.99/0.99, zero commits) + Clause 2 + 400 ms commit ---
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for step in 1...9 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
            if step == 6 { XCTAssertEqual(predictor.callCount, 1) } // 240 ms
            if step == 7 { XCTAssertEqual(predictor.callCount, 1) } // 280 ms (no duplicate)
            if step == 8 { XCTAssertEqual(predictor.callCount, 2) } // 320 ms
            if step == 9 { XCTAssertEqual(predictor.callCount, 2) } // 360 ms (no duplicate)
        }
        XCTAssertEqual(box.outboundTypes.filter { $0 == "input_audio_buffer.commit" }.count, 0)

        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        XCTAssertEqual(predictor.callCount, 5)
        XCTAssertEqual(box.outboundTypes.filter { $0 == "input_audio_buffer.commit" }.count, 1)

        // --- Utterance 2: Shadow probes return nil (inference failure) -> must still emit smart_turn.shadow ---
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        XCTAssertEqual(predictor.callCount, 8)
        XCTAssertEqual(box.outboundTypes.filter { $0 == "input_audio_buffer.commit" }.count, 2)

        // --- Utterance 3: Explicit commitAudioBuffer() after 240/320 ms shadow probes ---
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<9 { // 360 ms silence -> 240 & 320 ms shadow probes ran, no VAD commit yet
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }
        XCTAssertEqual(predictor.callCount, 10)
        try await client.commitAudioBuffer()
        XCTAssertEqual(box.outboundTypes.filter { $0 == "input_audio_buffer.commit" }.count, 3)

        telemetry.flush()
        let records = try readTelemetryRecords(in: tmpDir)

        let shadowRecords = records.filter { ($0["name"] as? String) == "smart_turn.shadow" }
        XCTAssertEqual(shadowRecords.count, 4)

        // Streak 1 (mid-sentence pause): did_resume_after_shadow == true, probs + actual_ms + infer_ms present
        XCTAssertEqual(shadowRecords[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_240ms_prob"] as? Double), 0.99, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_240_actual_ms"] as? Double), 240.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_240_infer_ms"] as? Double), 2.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_320ms_prob"] as? Double), 0.99, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_320_actual_ms"] as? Double), 320.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[0]["shadow_320_infer_ms"] as? Double), 2.5, accuracy: 0.01)
        XCTAssertEqual(shadowRecords[0]["did_resume_after_shadow"] as? Bool, true)
        XCTAssertEqual(shadowRecords[0]["outcome"] as? String, "resumed")

        // Streak 2 (final commit): probs + actual_ms + infer_ms present
        XCTAssertEqual(shadowRecords[1]["utterance_id"] as? String, "u001")
        XCTAssertEqual(try XCTUnwrap(shadowRecords[1]["shadow_240ms_prob"] as? Double), 0.87, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[1]["shadow_240_actual_ms"] as? Double), 240.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[1]["shadow_320ms_prob"] as? Double), 0.93, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[1]["shadow_320_actual_ms"] as? Double), 320.0, accuracy: 0.1)
        XCTAssertEqual(shadowRecords[1]["did_resume_after_shadow"] as? Bool, false)
        XCTAssertEqual(shadowRecords[1]["outcome"] as? String, "commit")

        // Streak 3 (predictor returned nil): actual_ms & infer_ms still present while prob keys are omitted
        XCTAssertEqual(shadowRecords[2]["utterance_id"] as? String, "u002")
        XCTAssertNil(shadowRecords[2]["shadow_240ms_prob"])
        XCTAssertNil(shadowRecords[2]["shadow_320ms_prob"])
        XCTAssertEqual(try XCTUnwrap(shadowRecords[2]["shadow_240_actual_ms"] as? Double), 240.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[2]["shadow_240_infer_ms"] as? Double), 0.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[2]["shadow_320_actual_ms"] as? Double), 320.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[2]["shadow_320_infer_ms"] as? Double), 0.0, accuracy: 0.01)
        XCTAssertEqual(shadowRecords[2]["did_resume_after_shadow"] as? Bool, false)

        // Streak 4 (explicit commitAudioBuffer): extracted before vad.reset() with outcome == "manual_commit"
        XCTAssertEqual(shadowRecords[3]["utterance_id"] as? String, "u003")
        XCTAssertEqual(try XCTUnwrap(shadowRecords[3]["shadow_240ms_prob"] as? Double), 0.71, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[3]["shadow_320ms_prob"] as? Double), 0.82, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[3]["shadow_240_actual_ms"] as? Double), 240.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(shadowRecords[3]["shadow_320_actual_ms"] as? Double), 320.0, accuracy: 0.1)
        XCTAssertEqual(shadowRecords[3]["did_resume_after_shadow"] as? Bool, false)
        XCTAssertEqual(shadowRecords[3]["outcome"] as? String, "manual_commit")

        // Single-event ownership: smart_turn.probe and vad.utterance_metrics must NOT duplicate shadow fields.
        let probes = records.filter { ($0["name"] as? String) == "smart_turn.probe" }
        XCTAssertEqual(probes.count, 2)
        for probe in probes {
            XCTAssertNil(probe["shadow_240ms_prob"])
            XCTAssertNil(probe["shadow_320ms_prob"])
            XCTAssertNil(probe["did_resume_after_shadow"])
        }
        let metrics = records.filter { ($0["name"] as? String) == "vad.utterance_metrics" }
        XCTAssertEqual(metrics.count, 3)
        for metric in metrics {
            XCTAssertNil(metric["shadow_240ms_prob"])
            XCTAssertNil(metric["shadow_320ms_prob"])
            XCTAssertNil(metric["did_resume_after_shadow"])
        }
    }

    func testActorReentrancyDuringSendAudioAppendPreservesFrozenUtteranceIDsAcrossOverlappingTurns() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-reentrancy-uid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let envCfg = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tmpDir.path,
            "SKYDIVE_SMART_TURN_SHADOW_PROBES": "1",
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: envCfg, directory: tmpDir, enabledOverride: true)
        let clock = SteppedMockClock(start: 1000.0)
        // Utterance A: 240ms shadow 0.85, 320ms shadow 0.90, 400ms commit 0.96
        // Utterance B: 240ms shadow 0.81, 320ms shadow 0.88, 400ms commit 0.95
        let predictor = SteppedSequencePredictor(
            responses: [0.85, 0.90, 0.96, 0.81, 0.88, 0.95],
            inferenceMs: 3.0
        )

        final class ReentrancyGate: @unchecked Sendable {
            private let lock = NSLock()
            private var appendCount = 0
            private var didTriggerB = false
            private var resumeA: CheckedContinuation<Void, Never>?
            private var onTriggerB: (@Sendable () -> Void)?
            private var events: [(String, String?)] = []

            func setTriggerB(_ block: @escaping @Sendable () -> Void) {
                lock.withLock { onTriggerB = block }
            }

            func recordEvent(_ tag: String, uid: String?) {
                lock.withLock { events.append((tag, uid)) }
            }

            var recordedEvents: [(String, String?)] {
                lock.withLock { events }
            }

            var didSuspendForReentrancy: Bool {
                lock.withLock { didTriggerB }
            }

            func handleOutbound(_ raw: String) async {
                guard raw.contains("\"input_audio_buffer.append\"") else { return }
                let shouldSuspend: Bool = lock.withLock {
                    appendCount += 1
                    // Utterance A sends: 4 speech chunks + 10 silence chunks = 14 appends.
                    // Suspend on the 14th append (A's committing chunk) right before A calls sendCommit!
                    if appendCount == 14 && !didTriggerB {
                        didTriggerB = true
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    let trigger = lock.withLock { onTriggerB }
                    await withCheckedContinuation { cont in
                        lock.withLock { resumeA = cont }
                        trigger?()
                    }
                }
            }

            func releaseA() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    let c = resumeA
                    resumeA = nil
                    return c
                }
                cont?.resume()
            }
        }

        let gate = ReentrancyGate()
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default
            ),
            outboundSenderOverride: { raw in
                await gate.handleOutbound(raw)
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            switch event {
            case .speechStarted:
                gate.recordEvent("speechStarted", uid: uid)
            case .speechStopped:
                gate.recordEvent("speechStopped", uid: uid)
            default:
                break
            }
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech40 = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
        let floor40 = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

        // When Utterance A suspends inside `await sendAudioAppend` on its committing 10th silence chunk,
        // concurrently drive Utterance B's speech onset (2 frames -> didStartSpeech allocates "u002")
        // before releasing Utterance A to finish `sendCommit` and `notifySpeechStopped`!
        let bOnsetDone = XCTestExpectation(description: "Utterance B onset completed while A suspended")
        gate.setTriggerB {
            Task {
                clock.advance(ms: 40)
                await client.appendAudioPCM16(speech40)
                clock.advance(ms: 40)
                await client.appendAudioPCM16(speech40)
                gate.releaseA()
                bOnsetDone.fulfill()
            }
        }

        // Feed Utterance A: 4 speech frames + 10 silence frames (10th triggers early commit + suspension)
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }

        await fulfillment(of: [bOnsetDone], timeout: 3.0)

        // Finish Utterance B: 2 more speech frames (total 160 ms >= 120 ms) + 10 silence frames -> commits B!
        for _ in 0..<2 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(speech40)
        }
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(floor40)
        }

        telemetry.flush()
        let records = try readTelemetryRecords(in: tmpDir)

        // Verify reentrancy suspension genuinely fired and Utterance A kept "u001" while B kept "u002"!
        XCTAssertTrue(gate.didSuspendForReentrancy, "Test must suspend inside Utterance A's committing append")
        let probes = records.filter { ($0["name"] as? String) == "smart_turn.probe" }
        XCTAssertEqual(probes.count, 2)
        XCTAssertEqual(probes[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(probes[1]["utterance_id"] as? String, "u002")

        let shadows = records.filter { ($0["name"] as? String) == "smart_turn.shadow" }
        XCTAssertEqual(shadows.count, 2)
        XCTAssertEqual(shadows[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(shadows[1]["utterance_id"] as? String, "u002")

        let metrics = records.filter { ($0["name"] as? String) == "vad.utterance_metrics" }
        XCTAssertEqual(metrics.count, 2)
        XCTAssertEqual(metrics[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(metrics[1]["utterance_id"] as? String, "u002")

        let contextualEvents = gate.recordedEvents
        XCTAssertEqual(contextualEvents.filter { $0.0 == "speechStarted" }.map(\.1), ["u001", "u002"])
        XCTAssertEqual(contextualEvents.filter { $0.0 == "speechStopped" }.map(\.1), ["u001", "u002"])
    }
}
