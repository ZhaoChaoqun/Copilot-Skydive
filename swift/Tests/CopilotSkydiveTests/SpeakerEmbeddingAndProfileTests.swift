import CoreAudio
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - SpeakerEmbeddingAndProfileTests

final class SpeakerEmbeddingAndProfileTests: XCTestCase {

    // MARK: - Deterministic Helpers

    private func makeBasisVector(
        dimension: Int = SpeakerEmbeddingMath.embeddingDimension,
        seed: Int
    ) -> [Float] {
        var v = [Float](repeating: 0.0, count: dimension)
        // Spread deterministic orthogonal-ish support across disjoint blocks when seeds differ.
        let blockSize = 16
        let blockIndex = abs(seed) % (dimension / blockSize)
        let start = blockIndex * blockSize
        for i in 0..<blockSize {
            let phase = Double(i + 1) * Double((seed % 7) + 1) * 0.37
            v[start + i] = Float(cos(phase) + 0.5)
        }
        return SpeakerEmbeddingMath.l2Normalize(v) ?? v
    }

    private func makeBlendedUnitVector(
        _ a: [Float],
        _ b: [Float],
        weightA: Float,
        weightB: Float
    ) -> [Float] {
        let raw = zip(a, b).map { $0 * weightA + $1 * weightB }
        return SpeakerEmbeddingMath.l2Normalize(raw) ?? a
    }

    private func makeSineWaveform16k(
        durationMs: Int,
        frequencyHz: Double = 300.0,
        targetRMS: Double
    ) -> [Float] {
        let count = (SpeakerEmbeddingMath.sampleRate16k * durationMs) / 1000
        let peak = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var out = [Float](repeating: 0.0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(SpeakerEmbeddingMath.sampleRate16k)
            out[i] = Float(peak * sin(2.0 * .pi * frequencyHz * t))
        }
        return out
    }

    /// Generates speech-like modulated waveform (syllable bursts + brief pauses + upper harmonics).
    private func makeDrySpeechLikeWaveform16k(
        durationMs: Int,
        activeRMS: Double
    ) -> [Float] {
        let count = (SpeakerEmbeddingMath.sampleRate16k * durationMs) / 1000
        let peak = min(0.95, max(0.0, activeRMS * sqrt(2.0)))
        var out = [Float](repeating: 0.0, count: count)
        let syllablePeriodSamples = 3_200 // 200 ms cycle: 140 ms voiced burst, 60 ms brief valley
        for i in 0..<count {
            let posInCycle = i % syllablePeriodSamples
            let env: Double = (posInCycle < 2_240) ? 1.0 : 0.05
            let t = Double(i) / Double(SpeakerEmbeddingMath.sampleRate16k)
            // Mix fundamental (260 Hz) + consonant/formant energy (1800 Hz, 3400 Hz).
            let raw = 0.60 * sin(2.0 * .pi * 260.0 * t)
                + 0.45 * sin(2.0 * .pi * 1800.0 * t)
                + 0.30 * sin(2.0 * .pi * 3400.0 * t)
            out[i] = Float(peak * env * raw)
        }
        return out
    }

    private func makeTempStorageURL() throws -> (url: URL, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-speaker-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("speaker-profiles.json", isDirectory: false)
        return (fileURL, { try? FileManager.default.removeItem(at: dir) })
    }

    // MARK: - 1. Mean Normalization, L2 Normalization & Cosine Similarity Math

    func testMeanNormalizeFbankSubtractsPerBinMeanAndRejectsTooFewFrames() throws {
        let melBins = SpeakerEmbeddingMath.melBinCount

        // Reject T < 32 (31 frames must return nil).
        let shortFeatures = [Float](repeating: 1.5, count: 31 * melBins)
        XCTAssertNil(
            SpeakerEmbeddingMath.meanNormalizeFbank(shortFeatures, frameCount: 31, melBins: melBins),
            "CAM++ v2 requires T >= 32 feature frames"
        )

        // Verify exact per-bin zero mean across T = 40 frames for all 80 mel bins.
        let frames = 40
        var features = [Float](repeating: 0.0, count: frames * melBins)
        for t in 0..<frames {
            for b in 0..<melBins {
                // Distinct DC offset per mel bin + deterministic temporal variation.
                features[t * melBins + b] = Float(b) * 0.5 + Float(t) * 0.1 - 3.0
            }
        }

        let normalized = try XCTUnwrap(
            SpeakerEmbeddingMath.meanNormalizeFbank(features, frameCount: frames, melBins: melBins)
        )
        XCTAssertEqual(normalized.count, frames * melBins)

        for b in 0..<melBins {
            var sum = 0.0
            for t in 0..<frames {
                sum += Double(normalized[t * melBins + b])
            }
            let mean = sum / Double(frames)
            XCTAssertEqual(mean, 0.0, accuracy: 1e-4, "Mel bin \(b) mean must be ~0 after host mean normalization")
        }

        // Verify relative temporal slope within a bin is preserved exactly.
        let expectedStep: Float = 0.1
        XCTAssertEqual(normalized[1 * melBins + 5] - normalized[0 * melBins + 5], expectedStep, accuracy: 1e-5)

        // Non-finite input must be rejected cleanly.
        var bad = features
        bad[10] = .nan
        XCTAssertNil(SpeakerEmbeddingMath.meanNormalizeFbank(bad, frameCount: frames, melBins: melBins))
    }

    func testL2NormalizationAndCosineSimilarityMath() throws {
        // Zero vector and non-finite vector cannot be normalized.
        XCTAssertNil(SpeakerEmbeddingMath.l2Normalize([]))
        XCTAssertNil(SpeakerEmbeddingMath.l2Normalize([0.0, 0.0, 0.0]))
        XCTAssertNil(SpeakerEmbeddingMath.l2Normalize([1.0, .infinity, 0.0]))

        let raw: [Float] = [3.0, 4.0, 0.0]
        let unit = try XCTUnwrap(SpeakerEmbeddingMath.l2Normalize(raw))
        XCTAssertEqual(unit[0], 0.6, accuracy: 1e-6)
        XCTAssertEqual(unit[1], 0.8, accuracy: 1e-6)
        XCTAssertEqual(unit[2], 0.0, accuracy: 1e-6)

        let normSq = unit.reduce(0.0) { $0 + Double($1) * Double($1) }
        XCTAssertEqual(sqrt(normSq), 1.0, accuracy: 1e-6)

        // Identical, orthogonal, opposite, scaled, and mismatched cosine checks.
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([3, 4], [6, 8]), 1.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([1, 0, 0], [0, 1, 0]), 0.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([1, -2, 3], [-1, 2, -3]), -1.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([1, 2], [1, 2, 3]), 0.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([0, 0], [1, 0]), 0.0, accuracy: 1e-6)
    }

    // MARK: - 2. 24 kHz PCM16 -> 16 kHz Float32 Resampling Sanity

    func testResampling24kPCM16To16kFloatReusesSmartTurnResamplerCleanly() {
        let sampleRate24k = 24_000
        let sampleRate16k = 16_000
        let freq = 440.0
        let amplitude = 0.6

        var pcmSamples = [Int16](repeating: 0, count: sampleRate24k)
        var pcmData = Data(capacity: sampleRate24k * 2)
        for i in 0..<sampleRate24k {
            let t = Double(i) / Double(sampleRate24k)
            let sample = Int16(clamping: Int((amplitude * sin(2.0 * .pi * freq * t) * 32767.0).rounded()))
            pcmSamples[i] = sample
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcmData.append(contentsOf: $0) }
        }

        let fromSamples = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcmSamples)
        let fromData = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm16Data: pcmData)
        let directSmartTurn = SmartTurnAudioResampler.resample24kTo16kFloat(pcmSamples)

        XCTAssertEqual(fromSamples.count, sampleRate16k)
        XCTAssertEqual(fromData, fromSamples, "Little-endian Data decode + resample must match [Int16] resample bit-for-bit")
        XCTAssertEqual(fromSamples, directSmartTurn, "Must delegate directly to SmartTurnAudioResampler")

        var maxErr = 0.0
        for j in 0..<sampleRate16k {
            let expected = amplitude * sin(2.0 * .pi * freq * Double(j) / Double(sampleRate16k))
            maxErr = max(maxErr, abs(Double(fromSamples[j]) - expected))
        }
        XCTAssertLessThan(maxErr, 0.005)
    }

    // MARK: - 3. Sliding-Window Mixed / Overlap Speaker Detection

    func testSlidingWindowDetectsSpeakerSwitchForLongUtteranceAndSkipsShortUtterance() throws {
        let speakerA = makeBasisVector(seed: 0)
        let speakerB = makeBasisVector(seed: 3)
        XCTAssertLessThan(
            SpeakerEmbeddingMath.cosineSimilarity(speakerA, speakerB),
            0.1,
            "Fixture vectors A and B must be distinct speakers"
        )

        // Encode speaker identity in the mean amplitude of each audio slice so the mock backend
        // deterministically maps positive slices -> speakerA and negative slices -> speakerB.
        let backend = ClosureSpeakerEmbeddingBackend { slice in
            let mean = slice.reduce(0.0, +) / Float(max(1, slice.count))
            return mean >= 0 ? speakerA : speakerB
        }

        let engine = SpeakerEmbeddingEngine(
            backend: backend,
            configuration: SpeakerEmbeddingEngine.Configuration(
                slidingWindowActivationMs: 2_000,
                windowDurationSeconds: 1.5,
                windowStrideSeconds: 0.75,
                overlapCosineThreshold: 0.35
            )
        )

        // Case A: 3.0 s utterance switching from Speaker A (first 1.5 s) to Speaker B (second 1.5 s).
        let switchedWaveform = [Float](repeating: 0.25, count: 24_000) + [Float](repeating: -0.25, count: 24_000)
        let switchedAnalysis = try XCTUnwrap(engine.analyzeUtterance(waveform16k: switchedWaveform, voicedDurationMs: 3_000))
        XCTAssertGreaterThanOrEqual(switchedAnalysis.windowCount, 3)
        XCTAssertTrue(switchedAnalysis.isMixedSpeaker)
        XCTAssertTrue(switchedAnalysis.overlapDetected)
        XCTAssertLessThan(try XCTUnwrap(switchedAnalysis.minAdjacentCosine), 0.35)
        XCTAssertEqual(switchedAnalysis.primaryEmbedding.count, SpeakerEmbeddingMath.embeddingDimension)

        // Case B: Exact 2.0 s boundary (32_000 samples) with speaker switch halfway through.
        let boundarySwitched = [Float](repeating: 0.25, count: 16_000) + [Float](repeating: -0.25, count: 16_000)
        // First window [0..<24000] has 16k pos + 8k neg -> mean > 0 (A);
        // Tail window [8000..<32000] has 8k pos + 16k neg -> mean < 0 (B).
        let boundaryAnalysis = try XCTUnwrap(engine.analyzeUtterance(waveform16k: boundarySwitched, voicedDurationMs: 2_000))
        XCTAssertEqual(boundaryAnalysis.windowCount, 2, "2000 ms utterance must run >= 2 overlapping 1.5 s windows")
        XCTAssertTrue(boundaryAnalysis.overlapDetected)

        // Case C: Single consistent speaker over 3.0 s stays non-mixed (`overlapDetected == false`).
        let singleSpeakerWaveform = [Float](repeating: 0.25, count: 48_000)
        let consistentAnalysis = try XCTUnwrap(engine.analyzeUtterance(waveform16k: singleSpeakerWaveform, voicedDurationMs: 3_000))
        XCTAssertGreaterThanOrEqual(consistentAnalysis.windowCount, 3)
        XCTAssertFalse(consistentAnalysis.isMixedSpeaker)
        XCTAssertFalse(consistentAnalysis.overlapDetected)
        XCTAssertEqual(try XCTUnwrap(consistentAnalysis.minAdjacentCosine), 1.0, accuracy: 1e-5)

        // Case D: Short utterance (< 2000 ms) skips multi-window analysis completely.
        let shortWaveform = [Float](repeating: 0.25, count: 24_000) // 1.5 s
        let shortAnalysis = try XCTUnwrap(engine.analyzeUtterance(waveform16k: shortWaveform, voicedDurationMs: 1_500))
        XCTAssertEqual(shortAnalysis.windowCount, 1)
        XCTAssertNil(shortAnalysis.minAdjacentCosine)
        XCTAssertFalse(shortAnalysis.isMixedSpeaker)
        XCTAssertFalse(shortAnalysis.overlapDetected)
    }

    // MARK: - 4. Dynamic SNR Proximity Classification (Not Hardcoded Flat RMS)

    func testDynamicSNRProximityEstimatorAdaptsToNoiseFloorInsteadOfFlatRMSThreshold() {
        let quietEstimator = AcousticProximityEstimator()
        // Realistic MacBook microphone ambient floor (~0.002 linear RMS).
        for _ in 0..<10 {
            quietEstimator.observeAmbientFrame(rms: 0.002)
        }
        XCTAssertEqual(quietEstimator.currentNoiseFloorRMS, 0.002, accuracy: 0.0003)

        // Quiet room + near-field voice (0.06 RMS -> ~29.5 dB SNR) => .near
        let nearVoice = makeDrySpeechLikeWaveform16k(durationMs: 600, activeRMS: 0.06)
        let quietNear = quietEstimator.estimate(voicedWaveform16k: nearVoice)
        XCTAssertEqual(quietNear.proximity, .near)
        XCTAssertGreaterThan(quietNear.snrDB, 20.0)
        XCTAssertGreaterThan(quietNear.drrProxyDB, 6.0)

        // Quiet room + soft close voice (0.015 RMS against 0.001 studio floor -> ~23.5 dB SNR) => .near
        // Demonstrates dynamic SNR behavior rather than a rigid flat RMS gate.
        let softCloseVoice = makeDrySpeechLikeWaveform16k(durationMs: 600, activeRMS: 0.015)
        let studioNear = AcousticProximityEstimator.computeMetrics(
            voicedWaveform16k: softCloseVoice,
            noiseFloorRMS: 0.001
        )
        XCTAssertEqual(studioNear.proximity, .near)
        XCTAssertGreaterThan(studioNear.snrDB, 18.0)

        // High noise floor (0.025) + moderate/far voice (0.032 RMS -> ~2 dB SNR) => .far
        let noisyEstimator = AcousticProximityEstimator()
        for _ in 0..<120 {
            noisyEstimator.observeAmbientFrame(rms: 0.025)
        }
        XCTAssertGreaterThan(noisyEstimator.currentNoiseFloorRMS, 0.020)

        let farInNoise = makeSineWaveform16k(durationMs: 600, frequencyHz: 300.0, targetRMS: 0.030)
        let noisyFar = noisyEstimator.estimate(voicedWaveform16k: farInNoise)
        XCTAssertEqual(noisyFar.proximity, .far)
        XCTAssertLessThan(noisyFar.snrDB, 8.0)

        // Quiet room (0.002) + mid-distance voice (0.008 RMS -> ~12 dB SNR) => .mid
        let midVoice = makeSineWaveform16k(durationMs: 600, frequencyHz: 1200.0, targetRMS: 0.008)
        let quietMid = AcousticProximityEstimator.computeMetrics(
            voicedWaveform16k: midVoice,
            noiseFloorRMS: 0.002
        )
        XCTAssertEqual(quietMid.proximity, .mid)

        // Silence / insufficient audio => .unknown
        let silenceMetrics = AcousticProximityEstimator.computeMetrics(
            voicedWaveform16k: [Float](repeating: 0.0, count: 1_000),
            noiseFloorRMS: 0.002
        )
        XCTAssertEqual(silenceMetrics.proximity, .unknown)
        XCTAssertEqual(
            AcousticProximityEstimator.computeMetrics(voicedWaveform16k: [0.1, 0.2], noiseFloorRMS: 0.002).proximity,
            .unknown
        )
    }

    // MARK: - 5. Per-Device Bucket Isolation

    func testPerDeviceBucketIsolationPreventsFalseRejectionOnUncalibratedAirPods() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let ownerMacVec = makeBasisVector(seed: 0)
        let ownerAirPodsVec = makeBasisVector(seed: 5) // HFP 8 kHz shifts embedding space substantially

        // Calibrate ONLY the built-in MacBook mic.
        let enrolled = store.recordAutoEnrollmentCandidate(
            embedding: ownerMacVec,
            deviceBucket: .builtInMic,
            voicedMs: 2_000,
            snrDB: 22.0,
            isWakeConfirmed: true
        )
        XCTAssertTrue(enrolled)
        XCTAssertTrue(store.isCalibrated(for: .builtInMic))
        XCTAssertFalse(store.isCalibrated(for: .airPodsOrBluetoothHFP))

        // On calibrated builtInMic, a distinct speaker IS classified as `.other(1)` with `.high` confidence.
        let coworkerOnMac = store.score(
            embedding: ownerAirPodsVec,
            deviceBucket: .builtInMic,
            voicedMs: 1_800
        )
        XCTAssertEqual(coworkerOnMac.speakerLabel, .other(1))
        XCTAssertEqual(coworkerOnMac.confidence, .high)
        XCTAssertTrue(coworkerOnMac.isCalibratedForDevice)

        // Switching to uncalibrated AirPods MUST NOT produce non-owner `.high` confidence!
        let airPodsUncalibrated = store.score(
            embedding: ownerAirPodsVec,
            deviceBucket: .airPodsOrBluetoothHFP,
            voicedMs: 2_200
        )
        XCTAssertFalse(airPodsUncalibrated.isCalibratedForDevice)
        XCTAssertEqual(airPodsUncalibrated.speakerLabel, .unknown)
        XCTAssertEqual(airPodsUncalibrated.confidence, .low)
        XCTAssertEqual(airPodsUncalibrated.similarity, 0.0, accuracy: 1e-6)

        // Enrolling on AirPods calibrates AirPods independently without affecting builtInMic or USB mics.
        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerAirPodsVec,
                deviceBucket: .airPodsOrBluetoothHFP,
                voicedMs: 1_800,
                snrDB: 18.0,
                isWakeConfirmed: true
            )
        )
        let airPodsOwner = store.score(
            embedding: ownerAirPodsVec,
            deviceBucket: .airPodsOrBluetoothHFP,
            voicedMs: 1_500
        )
        XCTAssertTrue(airPodsOwner.isCalibratedForDevice)
        XCTAssertEqual(airPodsOwner.speakerLabel, .owner)
        XCTAssertEqual(airPodsOwner.confidence, .high)

        // Separate external USB mic remains independently uncalibrated.
        let usbBucket = AudioDeviceBucket.externalUSB(uid: "USB-Audio-Shure-MV7")
        let usbResult = store.score(embedding: ownerMacVec, deviceBucket: usbBucket, voicedMs: 2_000)
        XCTAssertFalse(usbResult.isCalibratedForDevice)
        XCTAssertEqual(usbResult.confidence, .low)

        // Verify AudioDeviceBucket CoreAudio transport classification.
        XCTAssertEqual(
            AudioDeviceBucket.classify(deviceName: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn, uid: "BuiltInMic"),
            .builtInMic
        )
        XCTAssertEqual(
            AudioDeviceBucket.classify(deviceName: "AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth, uid: "BT-123"),
            .airPodsOrBluetoothHFP
        )
        XCTAssertEqual(
            AudioDeviceBucket.classify(deviceName: "Shure MV7", transportType: kAudioDeviceTransportTypeUSB, uid: "USB-MV7"),
            .externalUSB(uid: "USB-MV7")
        )
    }

    // MARK: - 6. Silent Auto-Enrollment Gates & K = 5 Multi-Prototype Cap

    func testSilentAutoEnrollmentGatesAndMaxPrototypeCap() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let baseOwner = makeBasisVector(seed: 0)

        // Gate 1: Must be wake-confirmed.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: baseOwner,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 20.0,
                isWakeConfirmed: false
            )
        )

        // Gate 2: Must have voicedMs >= 1500.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: baseOwner,
                deviceBucket: .builtInMic,
                voicedMs: 1_499,
                snrDB: 20.0,
                isWakeConfirmed: true
            )
        )

        // Gate 3: Must have snrDB >= 15.0.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: baseOwner,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 14.9,
                isWakeConfirmed: true
            )
        )

        // Gate 4: Must NOT be mixed/overlapping speech.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: baseOwner,
                deviceBucket: .builtInMic,
                voicedMs: 2_500,
                snrDB: 25.0,
                isWakeConfirmed: true,
                isMixedSpeaker: true
            )
        )
        XCTAssertFalse(store.isCalibrated(for: .builtInMic))

        // All gates met -> accepted!
        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: baseOwner,
                deviceBucket: .builtInMic,
                voicedMs: 1_500,
                snrDB: 15.0,
                isWakeConfirmed: true,
                isMixedSpeaker: false
            )
        )
        XCTAssertEqual(store.ownerPrototypes(for: .builtInMic).count, 1)

        // Very similar candidate (>= 0.85) merges via quality-weighted EMA instead of duplicating slots.
        let nearDuplicate = makeBlendedUnitVector(baseOwner, makeBasisVector(seed: 1), weightA: 0.96, weightB: 0.04)
        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: nearDuplicate,
                deviceBucket: .builtInMic,
                voicedMs: 2_200,
                snrDB: 24.0,
                isWakeConfirmed: true
            )
        )
        XCTAssertEqual(store.ownerPrototypes(for: .builtInMic).count, 1)
        XCTAssertEqual(store.ownerPrototypes(for: .builtInMic).first?.sampleCount, 2)

        // Unrelated coworker vector (sim < 0.35) cannot silently poison an already-calibrated bucket.
        let unrelatedCoworker = makeBasisVector(seed: 7)
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: unrelatedCoworker,
                deviceBucket: .builtInMic,
                voicedMs: 2_500,
                snrDB: 25.0,
                isWakeConfirmed: true
            )
        )

        // Diverse Owner vocal variations (0.55..0.75 cosine to base) fill up to K = 5 and never exceed K = 5.
        for seed in 1...8 {
            let diverseOwner = makeBlendedUnitVector(baseOwner, makeBasisVector(seed: seed), weightA: 0.65, weightB: 0.75)
            XCTAssertTrue(
                store.recordAutoEnrollmentCandidate(
                    embedding: diverseOwner,
                    deviceBucket: .builtInMic,
                    voicedMs: 2_000,
                    snrDB: 20.0 + Double(seed),
                    isWakeConfirmed: true
                )
            )
        }
        XCTAssertEqual(
            store.ownerPrototypes(for: .builtInMic).count,
            SpeakerProfileStore.defaultMaxPrototypesPerDevice,
            "Owner prototypes per device bucket must stay capped at K = 5"
        )
    }

    // MARK: - 7. Short Utterance (< 1000 ms) Always Caps Confidence at .low

    func testShortUtteranceBelow1000msAlwaysCapsConfidenceAtLow() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let ownerVec = makeBasisVector(seed: 0)
        let otherVec = makeBasisVector(seed: 4)
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))

        // Short Owner utterance (e.g. "停", 350 ms) with sim = 1.0 MUST still cap confidence at .low.
        let shortOwner = store.score(embedding: ownerVec, deviceBucket: .builtInMic, voicedMs: 350)
        XCTAssertEqual(shortOwner.speakerLabel, .owner)
        XCTAssertEqual(shortOwner.similarity, 1.0, accuracy: 1e-5)
        XCTAssertEqual(shortOwner.confidence, .low)

        // Boundary 999 ms non-owner utterance MUST also stay .low (never hard-rejects short commands).
        let shortOther = store.score(embedding: otherVec, deviceBucket: .builtInMic, voicedMs: 999)
        XCTAssertEqual(shortOther.confidence, .low)
        XCTAssertEqual(store.sessionOtherClusterCount(for: .builtInMic), 0, "Short <1000 ms utterances must not pollute other_N clusters")

        // Mixed/overlapping utterance MUST also cap confidence at .low even when >= 2000 ms.
        let mixedResult = store.score(
            embedding: otherVec,
            deviceBucket: .builtInMic,
            voicedMs: 2_500,
            overlapDetected: true
        )
        XCTAssertTrue(mixedResult.overlapDetected)
        XCTAssertEqual(mixedResult.confidence, .low)

        // Exact 1000 ms clean utterances unlock full confidence tiering.
        let fullOwner = store.score(embedding: ownerVec, deviceBucket: .builtInMic, voicedMs: 1_000)
        XCTAssertEqual(fullOwner.speakerLabel, .owner)
        XCTAssertEqual(fullOwner.confidence, .high)

        let fullOther1 = store.score(embedding: otherVec, deviceBucket: .builtInMic, voicedMs: 1_000)
        XCTAssertEqual(fullOther1.speakerLabel, .other(1))
        XCTAssertEqual(fullOther1.confidence, .high)

        // Repeating the same non-owner speaker maps back to `.other(1)`; a new non-owner gets `.other(2)`.
        let fullOther1Again = store.score(embedding: otherVec, deviceBucket: .builtInMic, voicedMs: 1_200)
        XCTAssertEqual(fullOther1Again.speakerLabel, .other(1))

        let secondOtherVec = makeBasisVector(seed: 8)
        let fullOther2 = store.score(embedding: secondOtherVec, deviceBucket: .builtInMic, voicedMs: 1_200)
        XCTAssertEqual(fullOther2.speakerLabel, .other(2))
        XCTAssertEqual(store.sessionOtherClusterCount(for: .builtInMic), 2)
    }

    // MARK: - 8. Atomic 0600 Persistence, Privacy Schema & Clear Operations

    func testAtomic0600PersistenceRoundTripPrivacyContractAndClearAll() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let macOwner = makeBasisVector(seed: 0)
        let airPodsOwner = makeBasisVector(seed: 2)
        let coworker = makeBasisVector(seed: 6)

        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: macOwner,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 22.0,
                isWakeConfirmed: true
            )
        )
        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: airPodsOwner,
                deviceBucket: .airPodsOrBluetoothHFP,
                voicedMs: 1_800,
                snrDB: 19.0,
                isWakeConfirmed: true
            )
        )

        // Trigger a RAM-only `other_1` cluster and ensure it is NEVER persisted to disk.
        let otherScore = store.score(embedding: coworker, deviceBucket: .builtInMic, voicedMs: 1_800)
        XCTAssertEqual(otherScore.speakerLabel, .other(1))
        try store.save()

        // Verify POSIX permissions are strictly 0600 (owner read/write only).
        let attributes = try FileManager.default.attributesOfItem(atPath: storageURL.path)
        let posixPermissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posixPermissions, 0o600, "speaker-profiles.json must enforce strict POSIX 0600 permissions")

        // Verify serialized JSON contains ONLY numeric vectors + bucket metadata (ZERO audio/transcript/other clusters).
        let rawJSON = try String(contentsOf: storageURL, encoding: .utf8)
        let forbiddenPrivacyTokens = [
            "pcm", "waveform", "audio", "transcript", "utterance", "text", "other_1", "otherClusters"
        ]
        for token in forbiddenPrivacyTokens {
            XCTAssertFalse(
                rawJSON.localizedCaseInsensitiveContains(token),
                "Persisted speaker-profiles.json must never contain privacy-sensitive field '\(token)'"
            )
        }

        // Reload into a brand-new SpeakerProfileStore instance and verify exact round-trip.
        let reloaded = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: true)
        XCTAssertTrue(reloaded.isCalibrated(for: .builtInMic))
        XCTAssertTrue(reloaded.isCalibrated(for: .airPodsOrBluetoothHFP))
        XCTAssertEqual(reloaded.sessionOtherClusterCount(for: .builtInMic), 0, "Session other_N clusters must remain RAM-only")

        let reloadedMac = reloaded.score(embedding: macOwner, deviceBucket: .builtInMic, voicedMs: 1_500)
        XCTAssertEqual(reloadedMac.speakerLabel, .owner)
        XCTAssertEqual(reloadedMac.confidence, .high)
        XCTAssertEqual(reloadedMac.similarity, 1.0, accuracy: 1e-5)

        // Single-device clear removes only AirPods while keeping builtInMic persisted with 0600.
        reloaded.clearProfiles(forDeviceBucket: .airPodsOrBluetoothHFP)
        XCTAssertFalse(reloaded.isCalibrated(for: .airPodsOrBluetoothHFP))
        XCTAssertTrue(reloaded.isCalibrated(for: .builtInMic))

        let reloadedAfterPartialClear = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: true)
        XCTAssertFalse(reloadedAfterPartialClear.isCalibrated(for: .airPodsOrBluetoothHFP))
        XCTAssertTrue(reloadedAfterPartialClear.isCalibrated(for: .builtInMic))

        // One-click clearAllProfiles wipes memory and deletes the persistence file completely.
        reloadedAfterPartialClear.clearAllProfiles()
        XCTAssertFalse(reloadedAfterPartialClear.isCalibrated(for: .builtInMic))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageURL.path))

        let afterWipe = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: true)
        XCTAssertTrue(afterWipe.calibratedDeviceBuckets().isEmpty)
    }

    // MARK: - 9. Graceful Degradation When CoreML Models Are Absent & EnvConfig Parsing

    func testGracefulDegradationWhenCoreMLModelsAbsentOrDisabled() async throws {
        let emptyHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-missing-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyHome) }

        // No model files anywhere -> resolves to nil, engine isAvailable == false, zero crash.
        let env = EnvConfig(values: [
            "SKYDIVE_SPEAKER_EMBEDDING": "1",
            "SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR": emptyHome.path
        ])
        XCTAssertNil(
            CoreMLSpeakerEmbeddingBackend.resolveDefaultModelURLs(
                config: env,
                bundle: Bundle(for: SpeakerEmbeddingAndProfileTests.self),
                homeDirectory: emptyHome
            )
        )

        let engine = SpeakerEmbeddingEngine(
            config: env,
            bundle: Bundle(for: SpeakerEmbeddingAndProfileTests.self),
            homeDirectory: emptyHome
        )
        XCTAssertFalse(engine.isAvailable)
        let sampleWaveform = makeSineWaveform16k(durationMs: 2_000, targetRMS: 0.05)
        XCTAssertNil(engine.extractEmbedding(waveform16k: sampleWaveform))
        XCTAssertNil(engine.analyzeUtterance(waveform16k: sampleWaveform))
        let asyncResult = await engine.analyzeUtteranceAsync(waveform16k: sampleWaveform)
        XCTAssertNil(asyncResult)

        // Explicit disable (`SKYDIVE_SPEAKER_EMBEDDING=0`) disables even if fake model files exist.
        let fakePrep = emptyHome.appendingPathComponent("CamPlusPreprocessor_v2.mlmodelc", isDirectory: true)
        let fakeEmbed = emptyHome.appendingPathComponent("CamPlusPlus_v2.mlmodelc", isDirectory: true)
        for dir in [fakePrep, fakeEmbed] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("weights"), withIntermediateDirectories: true)
            try Data([0x00]).write(to: dir.appendingPathComponent("coremldata.bin"))
            try Data([0x00]).write(to: dir.appendingPathComponent("weights/weight.bin"))
        }

        let disabledEnv = EnvConfig(values: [
            "SKYDIVE_SPEAKER_EMBEDDING": "0",
            "SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR": emptyHome.path
        ])
        XCTAssertFalse(disabledEnv.speakerEmbeddingEnabled)
        XCTAssertNil(
            CoreMLSpeakerEmbeddingBackend.resolveDefaultModelURLs(
                config: disabledEnv,
                bundle: Bundle(for: SpeakerEmbeddingAndProfileTests.self),
                homeDirectory: emptyHome
            )
        )

        // Verify EnvConfig speaker threshold parsing and clamping.
        let customEnv = EnvConfig(values: [
            "SKYDIVE_SPEAKER_OWNER_HIGH_THRESHOLD": "0.70",
            "SKYDIVE_SPEAKER_OWNER_MEDIUM_THRESHOLD": "0.85", // clamped <= high (0.70)
            "SKYDIVE_SPEAKER_OVERLAP_COSINE_THRESHOLD": "0.40",
            "SKYDIVE_SPEAKER_AUTO_ENROLL_MIN_SNR_DB": "18.5"
        ])
        XCTAssertEqual(customEnv.speakerOwnerHighThreshold, 0.70, accuracy: 1e-6)
        XCTAssertEqual(customEnv.speakerOwnerMediumThreshold, 0.70, accuracy: 1e-6)
        XCTAssertEqual(customEnv.speakerOverlapCosineThreshold, 0.40, accuracy: 1e-6)
        XCTAssertEqual(customEnv.speakerAutoEnrollMinSNRDB, 18.5, accuracy: 1e-6)
    }
}
