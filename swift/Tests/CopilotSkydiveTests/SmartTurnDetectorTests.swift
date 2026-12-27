import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Mock Predictor

private final class SequenceTurnPredictor: AcousticTurnPredictor, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Double?]
    private var fallback: Double?
    private var recordedInputs: [[Int16]] = []

    init(responses: [Double?], fallback: Double? = nil) {
        self.responses = responses
        self.fallback = fallback
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedInputs.count
    }

    var capturedSnapshots: [[Int16]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedInputs
    }

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        recordedInputs.append(pcm24kMono)
        if !responses.isEmpty {
            return responses.removeFirst()
        }
        return fallback
    }
}

private actor SmartTurnOutboundRecorder {
    private var payloads: [String] = []

    func record(_ raw: String) {
        payloads.append(raw)
    }

    func decodedTypes() -> [String] {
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

// MARK: - SmartTurnDetectorTests

final class SmartTurnDetectorTests: XCTestCase {

    // MARK: - PCM16 Helpers

    private func makePCM16Chunk(
        durationMs: Int,
        sampleRate: Int = 24_000,
        amplitude: Double
    ) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let clamped = min(1.0, max(0.0, amplitude))
        let peak = Int16(clamping: Int((clamped * 32767.0).rounded()))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let sample: Int16 = (i % 2 == 0) ? peak : -peak
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeConstantPCM16Chunk(
        sampleValue: Int16,
        durationMs: Int,
        sampleRate: Int = 24_000
    ) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        var data = Data(capacity: sampleCount * 2)
        var le = sampleValue.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Array($0) }
        for _ in 0..<sampleCount {
            data.append(contentsOf: bytes)
        }
        return data
    }

    // MARK: - 1. Resampling & Right-Aligned Windowing

    func testResampler24kTo16kAccuracyOn440HzSineWave() {
        let sampleRate24k = 24_000
        let sampleRate16k = 16_000
        let freq = 440.0
        let amplitude = 0.75

        var pcm24k = [Int16](repeating: 0, count: sampleRate24k)
        for i in 0..<sampleRate24k {
            let t = Double(i) / Double(sampleRate24k)
            let value = amplitude * sin(2.0 * .pi * freq * t)
            pcm24k[i] = Int16(clamping: Int((value * 32767.0).rounded()))
        }

        let resampled = SmartTurnAudioResampler.resample24kTo16kFloat(pcm24k)
        XCTAssertEqual(resampled.count, sampleRate16k)

        var maxAbsError: Double = 0.0
        for j in 0..<sampleRate16k {
            let sample = Double(resampled[j])
            XCTAssertGreaterThanOrEqual(sample, -1.0)
            XCTAssertLessThanOrEqual(sample, 1.0)

            let t = Double(j) / Double(sampleRate16k)
            let expected = amplitude * sin(2.0 * .pi * freq * t)
            maxAbsError = max(maxAbsError, abs(sample - expected))
        }
        XCTAssertLessThan(maxAbsError, 0.005, "3:2 linear interpolation error on 440 Hz sine should be < 0.005")
    }

    func testRightAlignedWindowPadsZerosAtFrontForShortTurn() {
        // 2 seconds at 24 kHz = 48_000 samples -> 32_000 samples at 16 kHz.
        let sampleVal: Int16 = 16_384 // exact 0.5 normalized
        let shortTurn = [Int16](repeating: sampleVal, count: 48_000)

        let window = SmartTurnAudioResampler.makeRightAlignedWindow(pcm24kMono: shortTurn)
        XCTAssertEqual(window.count, SmartTurnAudioResampler.windowSamples16k)

        let expectedPad = 128_000 - 32_000 // 96_000 leading zeros
        for i in 0..<expectedPad {
            if window[i] != 0.0 {
                XCTFail("Expected leading zero at index \(i), got \(window[i])")
                return
            }
        }
        XCTAssertEqual(window[expectedPad], 0.5, accuracy: 1e-6)
        XCTAssertEqual(window[expectedPad + 1], 0.5, accuracy: 1e-6)
        XCTAssertEqual(window[127_999], 0.5, accuracy: 1e-6)
    }

    func testRightAlignedWindowTruncatesLongTurnToTrailingEightSeconds() {
        // 10 seconds at 24 kHz = 240_000 samples:
        // First 2 s (48_000 samples) = 8192 (0.25); trailing 8 s (192_000 samples) = 16384 (0.50).
        let head = [Int16](repeating: 8_192, count: 48_000)
        let tail = [Int16](repeating: 16_384, count: 192_000)
        let longTurn = head + tail

        let window = SmartTurnAudioResampler.makeRightAlignedWindow(pcm24kMono: longTurn)
        XCTAssertEqual(window.count, SmartTurnAudioResampler.windowSamples16k)
        XCTAssertEqual(window[0], 0.5, accuracy: 1e-6, "Oldest 2 s must be dropped")
        XCTAssertEqual(window[64_000], 0.5, accuracy: 1e-6)
        XCTAssertEqual(window[127_999], 0.5, accuracy: 1e-6)
    }

    func testTurnAudioRingBufferWrapAroundUnalignedSliceAndReset() {
        var ring = TurnAudioRingBuffer(capacity: 6)
        ring.append(samples: [1, 2, 3, 4])
        XCTAssertEqual(ring.sampleCount, 4)
        XCTAssertEqual(ring.snapshot(), [1, 2, 3, 4])

        // Wrap around capacity (6) -> retains newest 6: [3, 4, 5, 6, 7, 8]
        ring.append(samples: [5, 6, 7, 8])
        XCTAssertEqual(ring.sampleCount, 6)
        XCTAssertEqual(ring.snapshot(), [3, 4, 5, 6, 7, 8])

        // Append via odd-byte-offset Data slice to verify alignment safety.
        var padded = Data([0xAA])
        for sample in [Int16(9), Int16(10)] {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { padded.append(contentsOf: $0) }
        }
        let unalignedSlice = padded.dropFirst(1)
        ring.append(pcm16Data: unalignedSlice)
        XCTAssertEqual(ring.snapshot(), [5, 6, 7, 8, 9, 10])

        // Single append larger than capacity keeps only the final `capacity` samples.
        ring.append(samples: [11, 12, 13, 14, 15, 16, 17, 18])
        XCTAssertEqual(ring.snapshot(), [13, 14, 15, 16, 17, 18])

        // O(1) reset clears logical count.
        ring.reset()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.snapshot(), [])
    }

    // MARK: - 2. Fast Commit at 200 ms

    func testSmartTurnFastCommitAt200msWithPreRollIncluded() {
        let predictor = SequenceTurnPredictor(responses: [0.87])
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 2,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: predictor)

        let pre1 = makeConstantPCM16Chunk(sampleValue: 1, durationMs: 50)
        let pre2 = makeConstantPCM16Chunk(sampleValue: 2, durationMs: 50)
        let speech = makePCM16Chunk(durationMs: 50, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 50, amplitude: 0.0)

        // Pre-roll frames (2 x 50 ms)
        _ = vad.process(pre1)
        _ = vad.process(pre2)

        // 300 ms speech (6 x 50 ms >= 250 ms minSpeechMs); frame 0 is tentative onset, frame 1+ confirms isSpeaking
        for idx in 0..<6 {
            let d = vad.process(speech)
            XCTAssertEqual(d.isSpeaking, idx >= 1)
            XCTAssertFalse(d.shouldCommit)
            XCTAssertNil(d.smartTurnProbe)
        }

        // 50, 100, 150 ms trailing silence -> no probe yet
        for _ in 0..<3 {
            let d = vad.process(silence)
            XCTAssertTrue(d.isSpeaking)
            XCTAssertFalse(d.shouldCommit)
            XCTAssertNil(d.smartTurnProbe)
        }
        XCTAssertEqual(predictor.callCount, 0)

        // 200 ms trailing silence -> Smart-Turn probes & commits immediately!
        let commitDecision = vad.process(silence)
        XCTAssertEqual(predictor.callCount, 1)
        XCTAssertTrue(commitDecision.didEndSpeech)
        XCTAssertTrue(commitDecision.shouldCommit)
        XCTAssertFalse(commitDecision.isSpeaking)
        XCTAssertEqual(commitDecision.smartTurnProbe?.decision, "commit")
        XCTAssertEqual(commitDecision.smartTurnProbe?.probability ?? -1, 0.87, accuracy: 1e-6)
        XCTAssertEqual(commitDecision.smartTurnProbe?.trailingSilenceMs ?? -1, 200.0, accuracy: 1e-3)

        // Buffer must include pre-roll (100 ms) + speech (300 ms) + trailing silence (200 ms) = 600 ms = 14_400 samples
        let captured = predictor.capturedSnapshots[0]
        XCTAssertEqual(captured.count, 14_400)
        XCTAssertEqual(captured[0], 1, "Pre-roll frame 1 should be at the start of turn buffer")
        XCTAssertEqual(captured[1_200], 2, "Pre-roll frame 2 should follow pre-roll frame 1")

        // Turn audio buffer must be cleared after commit.
        XCTAssertEqual(vad.turnBufferedSampleCount, 0)
    }

    // MARK: - 3. Mid-Sentence Holdback, 150 ms Re-Probing, Early Flip & 1200 ms Safety Cap

    func testSmartTurnHoldbackReprobesEvery150msAndCommitsWhenProbabilityFlips() {
        let predictor = SequenceTurnPredictor(responses: [0.18, 0.34, 0.72])
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 0,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: predictor)

        let speech = makePCM16Chunk(durationMs: 50, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 50, amplitude: 0.0)

        for _ in 0..<6 { _ = vad.process(speech) } // 300 ms speech

        var probeTimestamps: [Double] = []
        var commitAtMs: Double?

        for step in 1...12 {
            let elapsedSilenceMs = Double(step * 50)
            let d = vad.process(silence)
            if let probe = d.smartTurnProbe {
                probeTimestamps.append(probe.trailingSilenceMs)
            }
            if d.shouldCommit {
                commitAtMs = elapsedSilenceMs
                XCTAssertEqual(d.smartTurnProbe?.decision, "commit")
                break
            }
        }

        XCTAssertEqual(probeTimestamps, [200.0, 350.0, 500.0])
        XCTAssertEqual(commitAtMs, 500.0)
        XCTAssertEqual(predictor.callCount, 3)
        XCTAssertEqual(vad.turnBufferedSampleCount, 0)
    }

    func testSmartTurnSafetyCapForcesCommitAt1200msWhenAlwaysIncomplete() {
        let predictor = SequenceTurnPredictor(responses: [], fallback: 0.12)
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 0,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: predictor)

        let speech = makePCM16Chunk(durationMs: 50, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 50, amplitude: 0.0)

        for _ in 0..<6 { _ = vad.process(speech) } // 300 ms speech

        var probeSilences: [Double] = []
        var committedAtMs: Double?
        var finalDecisionTag: String?

        for step in 1...30 {
            let silenceMs = Double(step * 50)
            let d = vad.process(silence)
            if let probe = d.smartTurnProbe, probe.decision == "hold" {
                probeSilences.append(probe.trailingSilenceMs)
            }
            if d.shouldCommit {
                committedAtMs = silenceMs
                finalDecisionTag = d.smartTurnProbe?.decision
                break
            }
        }

        // Probed at 200, 350, 500, 650, 800, 950, 1100 ms (7 holds), then safety-cap commit at 1200 ms.
        XCTAssertEqual(probeSilences, [200.0, 350.0, 500.0, 650.0, 800.0, 950.0, 1100.0])
        XCTAssertEqual(predictor.callCount, 7)
        XCTAssertEqual(committedAtMs, 1200.0)
        XCTAssertEqual(finalDecisionTag, "max_silence_commit")
        XCTAssertEqual(vad.turnBufferedSampleCount, 0)
    }

    // MARK: - 4. Speech Resumption Cancels Pending Silence & Continues Same Buffer

    func testSpeechResumptionResetsProbeTimerAndContinuesSameTurnBuffer() {
        let predictor = SequenceTurnPredictor(responses: [0.22, 0.91])
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 1,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: predictor)

        let pre = makeConstantPCM16Chunk(sampleValue: 7, durationMs: 50)
        let speech = makePCM16Chunk(durationMs: 50, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 50, amplitude: 0.0)

        _ = vad.process(pre) // 50 ms pre-roll
        for _ in 0..<6 { _ = vad.process(speech) } // 300 ms speech

        // 200 ms pause -> Probe #1 returns 0.22 (hold)
        for _ in 0..<3 { XCTAssertNil(vad.process(silence).smartTurnProbe) }
        let probe1 = vad.process(silence)
        XCTAssertFalse(probe1.shouldCommit)
        XCTAssertEqual(probe1.smartTurnProbe?.decision, "hold")
        XCTAssertEqual(predictor.callCount, 1)

        // Extra 50 ms pause (total 250 ms), then user resumes speaking for 150 ms (3 x 50 ms)
        _ = vad.process(silence)
        let resume = vad.process(speech)
        XCTAssertTrue(resume.isSpeaking)
        XCTAssertFalse(resume.didStartSpeech, "Resuming mid-turn must not re-fire speechStarted")
        XCTAssertEqual(vad.trailingSilenceMs, 0.0, accuracy: 1e-6)
        _ = vad.process(speech)
        _ = vad.process(speech)

        // Pause again: probe timer must have reset to 200 ms (no probe at 50/100/150 ms)
        for _ in 0..<3 {
            let d = vad.process(silence)
            XCTAssertFalse(d.shouldCommit)
            XCTAssertNil(d.smartTurnProbe)
        }
        let probe2 = vad.process(silence)
        XCTAssertTrue(probe2.shouldCommit)
        XCTAssertEqual(probe2.smartTurnProbe?.decision, "commit")
        XCTAssertEqual(predictor.callCount, 2)

        // Snapshot #2 must contain the entire continuous turn:
        // 50 (pre) + 300 (speech1) + 250 (mid-pause) + 150 (speech2) + 200 (end-pause) = 950 ms = 22_800 samples.
        XCTAssertEqual(predictor.capturedSnapshots[1].count, 22_800)
        XCTAssertEqual(predictor.capturedSnapshots[1][0], 7)
        XCTAssertEqual(vad.turnBufferedSampleCount, 0)
    }

    // MARK: - 5. Short Burst Discard & Graceful Fallback

    func testShortBurstBelowMinSpeechNeverCallsPredictorAndClearsTurnBuffer() {
        let predictor = SequenceTurnPredictor(responses: [0.99])
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 200,
            minSpeechMs: 250,
            preRollChunks: 1,
            smartTurnProbeSilenceMs: 100,
            smartTurnRecheckIntervalMs: 50,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: predictor)

        let click = makePCM16Chunk(durationMs: 100, amplitude: 0.30)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        // Two 100ms frames (= 200ms) pass 2-frame onset, still below 250ms minSpeechMs
        _ = vad.process(click)
        _ = vad.process(click)
        XCTAssertFalse(vad.process(silence).shouldClearBuffer)
        let discard = vad.process(silence)

        XCTAssertEqual(predictor.callCount, 0, "Predictor must not run when speechDurationMs < minSpeechMs")
        XCTAssertTrue(discard.didEndSpeech)
        XCTAssertFalse(discard.shouldCommit)
        XCTAssertTrue(discard.shouldClearBuffer)
        XCTAssertEqual(vad.turnBufferedSampleCount, 0)
    }

    func testLegacyEnergyVADFallbackWhenPredictorIsNilCommitsAt600ms() {
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 0,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: nil)

        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        for _ in 0..<3 { _ = vad.process(speech) } // 300 ms

        // Must NOT commit at 100..500 ms; MUST commit at 600 ms with nil smartTurnProbe.
        for ms in stride(from: 100, through: 500, by: 100) {
            let d = vad.process(silence)
            XCTAssertFalse(d.shouldCommit, "Legacy VAD should not commit at \(ms) ms")
            XCTAssertNil(d.smartTurnProbe)
        }
        let commit = vad.process(silence)
        XCTAssertTrue(commit.shouldCommit)
        XCTAssertTrue(commit.didEndSpeech)
        XCTAssertNil(commit.smartTurnProbe)
    }

    func testPredictorDisableFlagsAndMissingModelReturnNilGracefully() {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-missing-smart-turn-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Missing model -> nil without crashing.
        XCTAssertNil(
            SmartTurnCoreMLPredictor.loadDefaultIfAvailable(
                config: EnvConfig(values: [:]),
                bundle: Bundle(for: SmartTurnDetectorTests.self),
                homeDirectory: tempHome
            )
        )

        // Explicitly disabled via SKYDIVE_SMART_TURN=0 or false -> nil even if a path is configured.
        XCTAssertNil(
            SmartTurnCoreMLPredictor.resolveDefaultModelURL(
                config: EnvConfig(values: [
                    "SKYDIVE_SMART_TURN": "0",
                    "SKYDIVE_SMART_TURN_MODEL_PATH": tempHome.path
                ]),
                bundle: Bundle(for: SmartTurnDetectorTests.self),
                homeDirectory: tempHome
            )
        )
        XCTAssertNil(
            SmartTurnCoreMLPredictor.resolveDefaultModelURL(
                config: EnvConfig(values: ["SKYDIVE_SMART_TURN": "false"]),
                bundle: Bundle(for: SmartTurnDetectorTests.self),
                homeDirectory: tempHome
            )
        )
    }

    func testPredictorReturningNilFallsBackToLegacySilenceDuration() {
        let failingPredictor = SequenceTurnPredictor(responses: [], fallback: nil)
        let cfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 0,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let vad = ClientEnergyVAD(configuration: cfg, predictor: failingPredictor)

        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        for _ in 0..<3 { _ = vad.process(speech) }

        var commitAtMs: Double?
        for step in 1...10 {
            let d = vad.process(silence)
            if d.shouldCommit {
                commitAtMs = Double(step * 100)
                XCTAssertEqual(d.smartTurnProbe?.decision, "fallback_commit")
                break
            }
        }
        XCTAssertEqual(commitAtMs, 600.0)
    }

    // MARK: - 6. AzureTranscriptionClient Integration & Telemetry

    func testAzureTranscriptionClientCommitsViaSmartTurnAndLogsStructuredTelemetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-smart-turn-telemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let telemetryConfig = EnvConfig(values: [
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_DIR": tempDir.path,
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com"
        ])
        let telemetry = TelemetryLogger(config: telemetryConfig)
        let recorder = SmartTurnOutboundRecorder()
        let predictor = SequenceTurnPredictor(responses: [0.21, 0.89])

        let vadCfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 250,
            preRollChunks: 0,
            smartTurnProbeSilenceMs: 200,
            smartTurnRecheckIntervalMs: 150,
            smartTurnThreshold: 0.50,
            smartTurnMaxSilenceMs: 1200
        )
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            turnDetectionMode: .clientEnergyVAD,
            vadConfiguration: vadCfg
        )
        let client = AzureTranscriptionClient(
            config: telemetryConfig,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) },
            turnPredictor: predictor,
            telemetry: telemetry
        )

        let enabled = await client.smartTurnEnabled()
        XCTAssertTrue(enabled)

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech = makePCM16Chunk(durationMs: 50, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 50, amplitude: 0.0)

        for _ in 0..<6 { await client.appendAudioPCM16(speech) } // 300 ms speech
        for _ in 0..<4 { await client.appendAudioPCM16(silence) } // 200 ms -> hold (0.21)

        let typesAfter200ms = await recorder.decodedTypes()
        XCTAssertFalse(typesAfter200ms.contains("input_audio_buffer.commit"), "Must hold at 200 ms when prob=0.21")

        for _ in 0..<3 { await client.appendAudioPCM16(silence) } // 350 ms -> commit (0.89)
        let typesAfter350ms = await recorder.decodedTypes()
        XCTAssertEqual(typesAfter350ms.last, "input_audio_buffer.commit")

        // Verify structured telemetry contains `smart_turn.probe` entries with prob, infer_ms, trailing_silence_ms, decision.
        let logFiles = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
        let logURL = try XCTUnwrap(logFiles.first)
        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }

        let probeEvents: [[String: Any]] = lines.compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["name"] as? String) == "smart_turn.probe" else {
                return nil
            }
            return obj
        }

        XCTAssertEqual(probeEvents.count, 2)
        XCTAssertEqual(probeEvents[0]["decision"] as? String, "hold")
        XCTAssertEqual((probeEvents[0]["prob"] as? Double) ?? -1, 0.21, accuracy: 1e-4)
        XCTAssertEqual((probeEvents[0]["trailing_silence_ms"] as? Double) ?? -1, 200.0, accuracy: 0.1)
        XCTAssertNotNil(probeEvents[0]["infer_ms"] as? Double)

        XCTAssertEqual(probeEvents[1]["decision"] as? String, "commit")
        XCTAssertEqual((probeEvents[1]["prob"] as? Double) ?? -1, 0.89, accuracy: 1e-4)
        XCTAssertEqual((probeEvents[1]["trailing_silence_ms"] as? Double) ?? -1, 350.0, accuracy: 0.1)
        XCTAssertNotNil(probeEvents[1]["infer_ms"] as? Double)
    }

    func testDefaultSmartTurnConfigurationHoldsAcrossCommaPauseAndCommitsAtUtteranceEnd() {
        // Default configuration must tolerate 240..360 ms intra-sentence punctuation pauses even when
        // Smart-Turn predicts high completion probability (passive shadow probes run at 240/320 ms only
        // for observation and NEVER commit), then commit cleanly once genuine end-of-turn silence reaches
        // the stepped early (380 ms@0.91), intermediate (440 ms@0.705), or standard (480 ms@0.50) window.
        let highProbPredictor = SequenceTurnPredictor(responses: [], fallback: 0.98)
        let vad = ClientEnergyVAD(configuration: .default, predictor: highProbPredictor)

        let speech = makePCM16Chunk(durationMs: 20, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 20, amplitude: 0.0)

        // Clause 1: 200 ms speech
        for _ in 0..<10 { _ = vad.process(speech) }
        XCTAssertTrue(vad.isSpeaking)

        // 340 ms intra-sentence comma/enumeration pause (17 x 20 ms): must NOT commit;
        // passive shadow probes observe at 240 ms and 320 ms only.
        var shadowMilestones: [Int] = []
        for step in 1...17 {
            let d = vad.process(silence)
            XCTAssertFalse(d.shouldCommit, "Default config must not split utterance during \(step * 20) ms pause")
            XCTAssertNil(d.smartTurnProbe)
            if let shadowProbe = d.smartTurnShadowProbe {
                shadowMilestones.append(shadowProbe.milestoneMs)
                XCTAssertEqual(shadowProbe.probability ?? -1, 0.98, accuracy: 1e-6)
            }
        }
        XCTAssertEqual(shadowMilestones, [240, 320])
        XCTAssertEqual(highProbPredictor.callCount, 2)

        // Clause 2 resumes: remains inside the same utterance and reports didResumeAfterShadow == true.
        for idx in 0..<10 {
            let d = vad.process(speech)
            XCTAssertFalse(d.didStartSpeech)
            XCTAssertFalse(d.shouldCommit)
            if idx == 0 {
                XCTAssertEqual(d.smartTurnShadowTelemetry?.didResumeAfterShadow, true)
                XCTAssertEqual(d.smartTurnShadowTelemetry?.shadow240msProb ?? -1, 0.98, accuracy: 1e-6)
                XCTAssertEqual(d.smartTurnShadowTelemetry?.shadow320msProb ?? -1, 0.98, accuracy: 1e-6)
            }
        }

        // True utterance end: 360 ms still holds, 380 ms early stepped probe commits with prob=0.98 >= 0.91.
        for step in 1...18 {
            let d = vad.process(silence)
            XCTAssertFalse(d.shouldCommit, "Must wait until 380 ms early probe (step \(step * 20) ms)")
        }
        let earlyCommit = vad.process(silence) // 380 ms
        XCTAssertEqual(highProbPredictor.callCount, 5) // 2 shadow (pause) + 2 shadow (end) + 1 early commit
        XCTAssertTrue(earlyCommit.shouldCommit)
        XCTAssertEqual(earlyCommit.smartTurnProbe?.earlySteppedCommit, true)
        XCTAssertEqual(earlyCommit.smartTurnProbe?.trailingSilenceMs ?? -1, 380.0, accuracy: 0.1)
        XCTAssertEqual(earlyCommit.smartTurnShadowTelemetry?.didResumeAfterShadow, false)

        // Standard fallback: prob=0.65 holds at 380 ms (< 0.91) and 440 ms (< 0.705) and commits cleanly at 480 ms.
        let standardPredictor = SequenceTurnPredictor(responses: [], fallback: 0.65)
        let standardVAD = ClientEnergyVAD(configuration: .default, predictor: standardPredictor)
        for _ in 0..<10 { _ = standardVAD.process(speech) }
        for step in 1...23 {
            let d = standardVAD.process(silence)
            XCTAssertFalse(d.shouldCommit, "prob=0.65 must hold until 480 ms standard probe (at \(step * 20) ms)")
        }
        let standardCommit = standardVAD.process(silence) // 480 ms
        XCTAssertEqual(standardPredictor.callCount, 5) // 240ms shadow + 320ms shadow + 380ms hold + 440ms hold + 480ms commit
        XCTAssertTrue(standardCommit.shouldCommit)
        XCTAssertEqual(standardCommit.smartTurnProbe?.earlySteppedCommit, false)
        XCTAssertEqual(standardCommit.smartTurnProbe?.trailingSilenceMs ?? -1, 480.0, accuracy: 0.1)
    }

    // MARK: - 7. On-Device CoreML Smoke Test (runs when ~/.copilot-skydive/models/smart_turn.mlmodelc is installed)

    func testRealCoreMLModelInferenceWhenCachedLocally() throws {
        guard let predictor = SmartTurnCoreMLPredictor.loadDefaultIfAvailable(config: EnvConfig(values: [:])) else {
            throw XCTSkip("Smart-Turn v3.2 CoreML model not installed locally; run scripts/fetch_smart_turn_model.sh")
        }

        _ = predictor.warmUp()
        let silence = [Int16](repeating: 0, count: 24_000)
        let prediction = try XCTUnwrap(predictor.predictEndOfTurnWithTiming(pcm24kMono: silence))
        XCTAssertGreaterThanOrEqual(prediction.probability, 0.0)
        XCTAssertLessThanOrEqual(prediction.probability, 1.0)
        XCTAssertGreaterThan(prediction.inferenceMs, 0.0)
    }
}
