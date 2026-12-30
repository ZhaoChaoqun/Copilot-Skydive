import CoreAudio
import CoreML
import Foundation
import os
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
            isWakeConfirmed: true,
            hasCompleteWindowCoverage: true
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
                isWakeConfirmed: false,
                hasCompleteWindowCoverage: true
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
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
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
                isMixedSpeaker: true,
                hasCompleteWindowCoverage: true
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
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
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
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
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
                    isWakeConfirmed: true,
                    hasCompleteWindowCoverage: true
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
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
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

    // MARK: - 10. Negative-Control Safety, Concurrency, Partial Failure & Honest Persistence Tests

    func testHardSafetyFloorsCannotBeWeakenedByConfigOrEnvOverrides() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        // Env override attempting to weaken auto-enroll SNR below 15.0 dB must clamp to 15.0 dB.
        let weakenedEnv = EnvConfig(values: [
            "SKYDIVE_SPEAKER_AUTO_ENROLL_MIN_SNR_DB": "5.0"
        ])
        XCTAssertEqual(weakenedEnv.speakerAutoEnrollMinSNRDB, 15.0, accuracy: 1e-6)

        // Even if Configuration is initialized with weakened values AND mutated directly afterward,
        // decision-time enforcement MUST preserve 1000ms / 1500ms / 15.0 dB hard safety floors.
        var weakenedConfig = SpeakerProfileStore.Configuration(
            minReliableVoicedMs: 0,
            autoEnrollMinVoicedMs: 200,
            autoEnrollMinSNRDB: 5.0
        )
        XCTAssertEqual(weakenedConfig.minReliableVoicedMs, 1_000)
        XCTAssertEqual(weakenedConfig.autoEnrollMinVoicedMs, 1_500)
        XCTAssertEqual(weakenedConfig.autoEnrollMinSNRDB, 15.0, accuracy: 1e-6)

        // Direct post-init property mutation attempting to weaken decision-time floors:
        weakenedConfig.minReliableVoicedMs = 0
        weakenedConfig.autoEnrollMinVoicedMs = 100
        weakenedConfig.autoEnrollMinSNRDB = 5.0

        let store = SpeakerProfileStore(
            storageURL: storageURL,
            configuration: weakenedConfig,
            loadFromDisk: false
        )
        let ownerVec = makeBasisVector(seed: 0)

        // Auto-enrollment must still reject < 1500 ms and < 15.0 dB SNR.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 1_499,
                snrDB: 22.0,
                isWakeConfirmed: true
            )
        )
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 14.9,
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
            )
        )
        XCTAssertTrue(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 1_500,
                snrDB: 15.0,
                isWakeConfirmed: true
            )
        )

        // Scoring must still cap confidence at .low below 1000 ms even with mutated config.
        let shortScore = store.score(embedding: ownerVec, deviceBucket: .builtInMic, voicedMs: 999)
        XCTAssertEqual(shortScore.confidence, .low)
        let reliableScore = store.score(embedding: ownerVec, deviceBucket: .builtInMic, voicedMs: 1_000)
        XCTAssertEqual(reliableScore.confidence, .high)
    }

    func testCalibratedBucketRejectsBystanderPoisoningAtCosine040AndEnforcesMutuallyExclusiveBounds() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        // Even with an explicit attempt to set consistency=0.20 and nonOwnerUpper=0.60 (> medium=0.48),
        // the store must enforce consistency > ownerMediumThreshold and nonOwnerUpper < ownerMediumThreshold.
        let cfg = SpeakerProfileStore.Configuration(
            ownerHighThreshold: 0.62,
            ownerMediumThreshold: 0.48,
            nonOwnerHighConfidenceUpperBound: 0.60,
            autoEnrollConsistencyThreshold: 0.20
        )
        XCTAssertGreaterThan(cfg.autoEnrollConsistencyThreshold, cfg.ownerMediumThreshold)
        XCTAssertGreaterThanOrEqual(cfg.autoEnrollConsistencyThreshold, 0.55)
        XCTAssertLessThan(cfg.nonOwnerHighConfidenceUpperBound, cfg.ownerMediumThreshold)

        let store = SpeakerProfileStore(storageURL: storageURL, configuration: cfg, loadFromDisk: false)
        let ownerVec = makeBasisVector(seed: 0)
        let orthoVec = makeBasisVector(seed: 1)
        XCTAssertEqual(SpeakerEmbeddingMath.cosineSimilarity(ownerVec, orthoVec), 0.0, accuracy: 1e-5)

        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertEqual(store.ownerPrototypes(for: .builtInMic).count, 1)

        // Construct a bystander embedding with exact cosine similarity 0.40 to the calibrated Owner.
        let bystanderAt040 = makeBlendedUnitVector(ownerVec, orthoVec, weightA: 0.40, weightB: sqrt(1.0 - 0.16))
        XCTAssertEqual(SpeakerEmbeddingMath.cosineSimilarity(ownerVec, bystanderAt040), 0.40, accuracy: 1e-4)

        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: bystanderAt040,
                deviceBucket: .builtInMic,
                voicedMs: 2_500,
                snrDB: 25.0,
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
            ),
            "Bystander at cosine 0.40 must NEVER poison an already-calibrated Owner profile"
        )
        XCTAssertEqual(store.ownerPrototypes(for: .builtInMic).count, 1)

        // Verify exact boundary at ownerMediumThreshold (0.48) classifies as .owner/.medium, never .other.
        let atMediumBoundary = makeBlendedUnitVector(ownerVec, orthoVec, weightA: 0.48, weightB: sqrt(1.0 - 0.48 * 0.48))
        let boundaryScore = store.score(embedding: atMediumBoundary, deviceBucket: .builtInMic, voicedMs: 1_500)
        XCTAssertEqual(boundaryScore.speakerLabel, .owner)
        XCTAssertEqual(boundaryScore.confidence, .medium)
    }

    func testPartialSlidingWindowFailureFiniteGuardsTinyNormCosineAndRealVADDuration() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        let ownerVec = makeBasisVector(seed: 0)
        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))

        // Sequence helper returning scripted window outputs.
        final class ScriptedBackend: SpeakerEmbeddingBackend, @unchecked Sendable {
            let isAvailable = true
            private let lock = NSLock()
            private var outputs: [[Float]?]
            init(_ outputs: [[Float]?]) { self.outputs = outputs }
            func extractEmbedding(waveform16k: [Float]) -> [Float]? {
                lock.lock()
                defer { lock.unlock() }
                return outputs.isEmpty ? nil : outputs.removeFirst()
            }
        }

        // Case 1: [A, nil] on a 2.0 s (2-window) utterance.
        let engine2 = SpeakerEmbeddingEngine(backend: ScriptedBackend([ownerVec, nil]))
        let wave2s = [Float](repeating: 0.2, count: 32_000)
        let analysis2 = try XCTUnwrap(engine2.analyzeUtterance(waveform16k: wave2s, voicedDurationMs: 2_000))
        XCTAssertEqual(analysis2.expectedWindowCount, 2)
        XCTAssertEqual(analysis2.windowCount, 1)
        XCTAssertFalse(analysis2.hasCompleteWindowCoverage)
        XCTAssertNil(analysis2.minAdjacentCosine)

        // Partial coverage MUST block auto-enrollment AND cap confidence at .low.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                analysis: analysis2,
                deviceBucket: .airPodsOrBluetoothHFP,
                snrDB: 25.0,
                isWakeConfirmed: true
            )
        )
        let score2 = store.score(analysis: analysis2, deviceBucket: .builtInMic)
        XCTAssertEqual(score2.confidence, .low)

        // Case 2: [A, nil, A] on a 3.0 s (3-window) utterance — must NOT bridge across nil!
        let engine3 = SpeakerEmbeddingEngine(backend: ScriptedBackend([ownerVec, nil, ownerVec]))
        let wave3s = [Float](repeating: 0.2, count: 48_000)
        let analysis3 = try XCTUnwrap(engine3.analyzeUtterance(waveform16k: wave3s, voicedDurationMs: 3_000))
        XCTAssertEqual(analysis3.expectedWindowCount, 3)
        XCTAssertEqual(analysis3.windowCount, 2)
        XCTAssertFalse(analysis3.hasCompleteWindowCoverage)
        XCTAssertNil(analysis3.minAdjacentCosine, "Must never compute adjacency across a failed middle window")

        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                analysis: analysis3,
                deviceBucket: .airPodsOrBluetoothHFP,
                snrDB: 25.0,
                isWakeConfirmed: true
            )
        )
        let score3 = store.score(analysis: analysis3, deviceBucket: .builtInMic)
        XCTAssertEqual(score3.confidence, .low)

        // Case 3: Non-finite / huge window config values must clamp cleanly without trapping.
        let extremeConfig = SpeakerEmbeddingEngine.Configuration(
            windowDurationSeconds: .infinity,
            windowStrideSeconds: 1e20,
            minTailCoverageSeconds: .nan,
            overlapCosineThreshold: .nan
        )
        XCTAssertTrue(extremeConfig.windowDurationSeconds.isFinite)
        XCTAssertTrue(extremeConfig.windowStrideSeconds.isFinite)
        XCTAssertTrue(extremeConfig.minTailCoverageSeconds.isFinite)
        XCTAssertTrue(extremeConfig.overlapCosineThreshold.isFinite)
        let safeEngine = SpeakerEmbeddingEngine(
            backend: ClosureSpeakerEmbeddingBackend { _ in ownerVec },
            configuration: extremeConfig
        )
        XCTAssertNotNil(safeEngine.analyzeUtterance(waveform16k: wave3s, voicedDurationMs: 3_000))

        // Case 4: Tiny-magnitude (1e-7) vectors must NOT underflow sqrt(normA * normB).
        let tinyA: [Float] = [1e-7, 2e-7, -1e-7]
        let tinyB: [Float] = [2e-7, 4e-7, -2e-7]
        XCTAssertEqual(SpeakerEmbeddingMath.cosineSimilarity(tinyA, tinyB), 1.0, accuracy: 1e-5)

        // Case 5: Omitting real VAD voicedDurationMs on 500ms speech + 2000ms silence must NOT
        // treat total 2500ms buffer length as voiced speech for auto-enrollment or high confidence.
        let silencePadded = [Float](repeating: 0.25, count: 8_000) + [Float](repeating: 0.0, count: 32_000)
        let unverifiedEngine = SpeakerEmbeddingEngine(backend: ClosureSpeakerEmbeddingBackend { _ in ownerVec })
        let unverified = try XCTUnwrap(unverifiedEngine.analyzeUtterance(waveform16k: silencePadded, voicedDurationMs: nil))
        XCTAssertEqual(unverified.audioDurationMs, 2_500)
        XCTAssertEqual(unverified.voicedDurationMs, 0)
        XCTAssertFalse(unverified.hasVerifiedVoicedDuration)
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                analysis: unverified,
                deviceBucket: .airPodsOrBluetoothHFP,
                snrDB: 25.0,
                isWakeConfirmed: true
            )
        )
        XCTAssertEqual(store.score(analysis: unverified, deviceBucket: .builtInMic).confidence, .low)
    }

    func testHonestPersistenceFailureOnReadOnlyDirectoryKeepsMemoryInSyncWithDisk() throws {
        // Root ignores POSIX 0555 directory permission checks; normal macOS developer runs are non-root.
        try XCTSkipIf(geteuid() == 0, "POSIX read-only directory test requires non-root UID")

        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("skydive-ro-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }

        let storageURL = dir.appendingPathComponent("speaker-profiles.json", isDirectory: false)
        let ownerVec = makeBasisVector(seed: 0)

        // 1. Write failure on read-only parent directory must return false AND leave memory uncalibrated.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let store1 = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        XCTAssertFalse(
            store1.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 22.0,
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
            ),
            "Failed disk write must report false instead of swallowing error"
        )
        XCTAssertFalse(store1.isCalibrated(for: .builtInMic), "Memory must stay in sync with disk on failed write")
        XCTAssertFalse(store1.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertFalse(store1.isCalibrated(for: .builtInMic))

        // 2. Restore write permissions, enroll cleanly, then lock directory read-only to test delete failure.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertTrue(store1.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertTrue(store1.isCalibrated(for: .builtInMic))
        XCTAssertTrue(fm.fileExists(atPath: storageURL.path))

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertFalse(
            store1.clearAllProfiles(),
            "clearAllProfiles must return false when on-disk file cannot be deleted"
        )
        XCTAssertTrue(
            store1.isCalibrated(for: .builtInMic),
            "In-memory profile must NOT be wiped when disk deletion fails (prevents resurrection divergence)"
        )
        XCTAssertFalse(store1.clearProfiles(forDeviceBucket: .builtInMic))
        XCTAssertTrue(store1.isCalibrated(for: .builtInMic))

        // 3. Restoring permissions allows clean deletion.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertTrue(store1.clearAllProfiles())
        XCTAssertFalse(store1.isCalibrated(for: .builtInMic))
        XCTAssertFalse(fm.fileExists(atPath: storageURL.path))
    }

    func testIsAvailableDoesNotBlockWhileSlowBackendHoldsInference() {
        let ownerVec = makeBasisVector(seed: 0)
        let enteredInference = DispatchSemaphore(value: 0)
        let releaseInference = DispatchSemaphore(value: 0)
        let inferenceDone = DispatchSemaphore(value: 0)

        let slowBackend = ClosureSpeakerEmbeddingBackend { _ in
            enteredInference.signal()
            _ = releaseInference.wait(timeout: .now() + 2.0)
            return ownerVec
        }
        let engine = SpeakerEmbeddingEngine(backend: slowBackend)
        let waveform = [Float](repeating: 0.2, count: 16_000)

        var extractedResult: [Float]?
        DispatchQueue.global(qos: .userInitiated).async {
            extractedResult = engine.extractEmbedding(waveform16k: waveform)
            inferenceDone.signal()
        }

        XCTAssertEqual(enteredInference.wait(timeout: .now() + 2.0), .success)

        // While the slow backend is actively holding inferenceLock, `isAvailable` must return immediately.
        let probeStart = CFAbsoluteTimeGetCurrent()
        let available = engine.isAvailable
        let probeElapsedMs = (CFAbsoluteTimeGetCurrent() - probeStart) * 1000.0

        XCTAssertTrue(available)
        XCTAssertLessThan(probeElapsedMs, 50.0, "isAvailable must never block on an active inference call")

        releaseInference.signal()
        XCTAssertEqual(inferenceDone.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(extractedResult?.count, SpeakerEmbeddingMath.embeddingDimension)
    }

    func testUnknownDeviceRouteNeverInheritsCalibratedBuiltInMic() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        // Verify CoreAudio failure / unknown device resolves to `.unknown` (NEVER `.builtInMic`).
        XCTAssertEqual(
            AudioDeviceBucket.resolveFromCoreAudioQuery(
                status: OSStatus(-1),
                deviceID: AudioDeviceID(42),
                deviceName: "MacBook Pro Microphone",
                transportType: kAudioDeviceTransportTypeBuiltIn,
                uid: "BuiltInMic"
            ),
            .unknown
        )
        XCTAssertEqual(
            AudioDeviceBucket.resolveFromCoreAudioQuery(
                status: noErr,
                deviceID: AudioDeviceID(kAudioObjectUnknown),
                deviceName: "MacBook Pro Microphone",
                transportType: kAudioDeviceTransportTypeBuiltIn,
                uid: "BuiltInMic"
            ),
            .unknown
        )
        XCTAssertEqual(
            AudioDeviceBucket.classify(deviceName: nil, transportType: nil, uid: nil),
            .unknown
        )

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let ownerVec = makeBasisVector(seed: 0)
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertTrue(store.isCalibrated(for: .builtInMic))

        // Unknown route MUST stay fail-safe uncalibrated (`.unknown` / `.low`), never inheriting `.builtInMic`.
        XCTAssertFalse(store.isCalibrated(for: .unknown))
        let unknownScore = store.score(embedding: ownerVec, deviceBucket: .unknown, voicedMs: 2_500)
        XCTAssertFalse(unknownScore.isCalibratedForDevice)
        XCTAssertEqual(unknownScore.speakerLabel, .unknown)
        XCTAssertEqual(unknownScore.confidence, .low)
        XCTAssertEqual(unknownScore.similarity, 0.0, accuracy: 1e-6)

        // Enrollment onto `.unknown` is also blocked so unknown routes can never poison a shared bucket.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .unknown,
                voicedMs: 2_500,
                snrDB: 25.0,
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: true
            )
        )
        XCTAssertFalse(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .unknown))
        XCTAssertFalse(store.isCalibrated(for: .unknown))
    }

    func testRawEmbeddingOverloadsFailClosedForLongUtteranceWithoutExplicitCoverageAndClampOwnerMediumThreshold() throws {
        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }

        // Extreme threshold override attempting ownerMediumThreshold = 1.0 must clamp <= 0.95
        // so consistency floor always remains strictly above ownerMediumThreshold.
        let extremeCfg = SpeakerProfileStore.Configuration(
            ownerHighThreshold: 1.0,
            ownerMediumThreshold: 1.0
        )
        XCTAssertLessThanOrEqual(extremeCfg.ownerMediumThreshold, 0.95)
        XCTAssertGreaterThan(extremeCfg.autoEnrollConsistencyThreshold, extremeCfg.ownerMediumThreshold)

        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        let ownerVec = makeBasisVector(seed: 0)

        // Raw-embedding auto-enroll with voicedMs = 2000 and OMITTED (nil) or false coverage MUST fail closed.
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 25.0,
                isWakeConfirmed: true
            )
        )
        XCTAssertFalse(
            store.recordAutoEnrollmentCandidate(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                snrDB: 25.0,
                isWakeConfirmed: true,
                hasCompleteWindowCoverage: false
            )
        )
        XCTAssertFalse(store.isCalibrated(for: .builtInMic))

        // Calibrate cleanly, then verify raw-embedding score(voicedMs: 2000) with omitted or false coverage
        // NEVER emits .high confidence; explicit true unlocks .high.
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertEqual(
            store.score(embedding: ownerVec, deviceBucket: .builtInMic, voicedMs: 2_000).confidence,
            .low
        )
        XCTAssertEqual(
            store.score(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                hasCompleteWindowCoverage: false
            ).confidence,
            .low
        )
        XCTAssertEqual(
            store.score(
                embedding: ownerVec,
                deviceBucket: .builtInMic,
                voicedMs: 2_000,
                hasCompleteWindowCoverage: true
            ).confidence,
            .high
        )
    }

    // MARK: - 11. CAM++ v2 Kaldi int16 Preprocessor Waveform Scale (32768.0)

    func testPreprocessorWaveformScalingMapsNormalizedSamplesToKaldiInt16Range() throws {
        XCTAssertEqual(SpeakerEmbeddingEngine.preprocessorWaveformScale, 32_768.0)
        XCTAssertEqual(CoreMLSpeakerEmbeddingBackend.preprocessorWaveformScale, 32_768.0)

        // Normalized [-1.0, 1.0] samples scale linearly by 32_768.0; out-of-range samples clamp first;
        // non-finite values map cleanly to 0.0.
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(0.5), 16_384.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(-0.25), -8_192.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(1.0), 32_768.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(-1.0), -32_768.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(2.5), 32_768.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(-3.0), -32_768.0, accuracy: 1e-4)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(.nan), 0.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(.infinity), 0.0, accuracy: 1e-6)
        XCTAssertEqual(SpeakerEmbeddingEngine.scaledPreprocessorSample(-.infinity), 0.0, accuracy: 1e-6)

        // Verify the actual MLMultiArray tensor builder rejects < 400 samples and populates scaled
        // Kaldi int16 values while keeping the caller's [-1.0, 1.0] input buffer and proximity math unscaled.
        XCTAssertNil(
            CoreMLSpeakerEmbeddingBackend.makePreprocessorWaveformArray(
                from: [Float](repeating: 0.1, count: SpeakerEmbeddingMath.minWaveformSamples - 1)
            )
        )

        var waveform = [Float](repeating: 0.06, count: SpeakerEmbeddingMath.minWaveformSamples)
        waveform[0] = 0.0
        waveform[1] = 0.002 // realistic hardware mic noise floor
        waveform[2] = 0.5
        waveform[3] = -0.25
        waveform[4] = 1.5
        waveform[5] = -2.0
        waveform[6] = .nan
        waveform[7] = .infinity
        waveform[8] = -.infinity

        let array = try XCTUnwrap(CoreMLSpeakerEmbeddingBackend.makePreprocessorWaveformArray(from: waveform))
        XCTAssertEqual(array.dataType, .float32)
        XCTAssertEqual(array.shape.map(\.intValue), [1, SpeakerEmbeddingMath.minWaveformSamples])

        let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
        let stride = array.strides.last?.intValue ?? 1
        XCTAssertEqual(ptr[0 * stride], 0.0, accuracy: 1e-6)
        XCTAssertEqual(ptr[1 * stride], 0.002 * 32_768.0, accuracy: 1e-2)
        XCTAssertEqual(ptr[2 * stride], 16_384.0, accuracy: 1e-4)
        XCTAssertEqual(ptr[3 * stride], -8_192.0, accuracy: 1e-4)
        XCTAssertEqual(ptr[4 * stride], 32_768.0, accuracy: 1e-4)
        XCTAssertEqual(ptr[5 * stride], -32_768.0, accuracy: 1e-4)
        XCTAssertEqual(ptr[6 * stride], 0.0, accuracy: 1e-6)
        XCTAssertEqual(ptr[7 * stride], 0.0, accuracy: 1e-6)
        XCTAssertEqual(ptr[8 * stride], 0.0, accuracy: 1e-6)
        XCTAssertEqual(ptr[9 * stride], 0.06 * 32_768.0, accuracy: 1e-2)

        // Proximity estimator RMS math must remain strictly on unscaled [-1.0, 1.0] samples.
        let unscaledSpeech = makeDrySpeechLikeWaveform16k(durationMs: 600, activeRMS: 0.06)
        let proximity = AcousticProximityEstimator.computeMetrics(
            voicedWaveform16k: unscaledSpeech,
            noiseFloorRMS: 0.002
        )
        XCTAssertLessThan(proximity.speechRMS, 1.0)
        XCTAssertEqual(proximity.proximity, .near)
    }

    func testRealCoreMLCamPlusV2EmbeddingsDoNotCollapseAcrossDistinctSignals() throws {
        let modelsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".copilot-skydive/models", isDirectory: true)
        let prepURL = modelsRoot.appendingPathComponent("\(CoreMLSpeakerEmbeddingBackend.preprocessorModelName).mlmodelc", isDirectory: true)
        let embedURL = modelsRoot.appendingPathComponent("\(CoreMLSpeakerEmbeddingBackend.embedderModelName).mlmodelc", isDirectory: true)

        try XCTSkipUnless(
            CoreMLSpeakerEmbeddingBackend.isValidCompiledModelDirectory(prepURL)
                && CoreMLSpeakerEmbeddingBackend.isValidCompiledModelDirectory(embedURL),
            "Local CAM++ v2 CoreML models not present in ~/.copilot-skydive/models; skipping real-model smoke test"
        )

        let backend = CoreMLSpeakerEmbeddingBackend(
            preprocessorURL: prepURL,
            embedderURL: embedURL
        )
        let engine = SpeakerEmbeddingEngine(backend: backend)
        XCTAssertTrue(engine.isAvailable)

        // Two acoustically distinct 2.0 s normalized [-1.0, 1.0] signals at realistic speech RMS (~0.05).
        // Without the * 32768.0 Kaldi waveform scale, CamPlusPreprocessor_v2 clips every mel bin to
        // log(eps) == -15.9424 and collapses both signals to identical embeddings (cosine == 1.0000).
        let sampleCount = SpeakerEmbeddingMath.sampleRate16k * 2
        var lowVoiceSignal = [Float](repeating: 0.0, count: sampleCount)
        var highVoiceSignal = [Float](repeating: 0.0, count: sampleCount)
        for i in 0..<sampleCount {
            let t = Double(i) / Double(SpeakerEmbeddingMath.sampleRate16k)
            let lowEnv = (i % 4_000) < 2_800 ? 1.0 : 0.08
            let lowRaw = 0.55 * sin(2.0 * .pi * 115.0 * t)
                + 0.35 * sin(2.0 * .pi * 460.0 * t)
                + 0.25 * sin(2.0 * .pi * 1_050.0 * t)
                + 0.15 * sin(2.0 * .pi * 2_250.0 * t)
            lowVoiceSignal[i] = Float(0.06 * lowEnv * lowRaw)

            let highEnv = (i % 2_600) < 1_700 ? 1.0 : 0.06
            let highRaw = 0.45 * sin(2.0 * .pi * 285.0 * t)
                + 0.35 * sin(2.0 * .pi * 920.0 * t)
                + 0.30 * sin(2.0 * .pi * 2_450.0 * t)
                + 0.25 * sin(2.0 * .pi * 3_800.0 * t)
            highVoiceSignal[i] = Float(0.06 * highEnv * highRaw)
        }

        let embLow = try XCTUnwrap(engine.extractEmbedding(waveform16k: lowVoiceSignal))
        let embLowRepeat = try XCTUnwrap(engine.extractEmbedding(waveform16k: lowVoiceSignal))
        let embHigh = try XCTUnwrap(engine.extractEmbedding(waveform16k: highVoiceSignal))

        XCTAssertEqual(embLow.count, SpeakerEmbeddingMath.embeddingDimension)
        XCTAssertEqual(embHigh.count, SpeakerEmbeddingMath.embeddingDimension)
        XCTAssertTrue(embLow.allSatisfy(\.isFinite))
        XCTAssertTrue(embHigh.allSatisfy(\.isFinite))

        let normLow = sqrt(embLow.reduce(0.0) { $0 + Double($1) * Double($1) })
        let normHigh = sqrt(embHigh.reduce(0.0) { $0 + Double($1) * Double($1) })
        XCTAssertEqual(normLow, 1.0, accuracy: 1e-4)
        XCTAssertEqual(normHigh, 1.0, accuracy: 1e-4)

        let repeatCosine = SpeakerEmbeddingEngine.cosineSimilarity(embLow, embLowRepeat)
        XCTAssertGreaterThan(repeatCosine, 0.999, "Identical input must produce deterministic embeddings")

        let crossCosine = SpeakerEmbeddingEngine.cosineSimilarity(embLow, embHigh)
        XCTAssertLessThan(
            crossCosine,
            0.99,
            "Distinct signals must NOT collapse to identical CAM++ v2 embeddings (got cosine=\(crossCosine))"
        )
    }

    // MARK: - Wave 1 PR-3a: Sliding-Window Streaming `evaluateLiveWindow`

    private func makePCM24kData(
        durationMs: Int,
        rms: Double,
        frequencyHz: Double = 300.0,
        dcOffset: Double = 0.0
    ) -> Data {
        let sampleCount = (SpeakerEmbeddingMath.sampleRate24k * durationMs) / 1000
        let peak = min(0.95, max(0.0, rms * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let t = Double(i) / Double(SpeakerEmbeddingMath.sampleRate24k)
            let val = min(0.99, max(-0.99, dcOffset + peak * sin(2.0 * .pi * frequencyHz * t)))
            let sample = Int16(clamping: Int((val * 32_767.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    func testEvaluateLiveWindowBelowMinDurationReturnsUnknownWithoutInvokingBackend() {
        let ownerVec = makeBasisVector(seed: 0)
        let backendCalls = OSAllocatedUnfairLock(initialState: 0)
        let backend = ClosureSpeakerEmbeddingBackend { _ in
            backendCalls.withLock { $0 += 1 }
            return ownerVec
        }
        let engine = SpeakerEmbeddingEngine(backend: backend)
        let profile = SpeakerEmbeddingEngine.LiveOwnerSpeakerProfile(
            prototypes: [ownerVec],
            ownerMediumThreshold: 0.48,
            overlapCosineThreshold: 0.35,
            noiseFloorRMS: 0.002
        )

        XCTAssertEqual(engine.evaluateLiveWindow(pcm24kMono: Data(), ownerProfile: profile), .unknown)
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 300, rms: 0.06), ownerProfile: profile),
            .unknown
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 599, rms: 0.06), ownerProfile: profile),
            .unknown
        )
        XCTAssertEqual(backendCalls.withLock { $0 }, 0, "< 600ms must return .unknown without invoking CAM++")
    }

    func testEvaluateLiveWindowClassifiesOwnerOtherGreyZoneLowSNRAndTrailingSlice() throws {
        let ownerVec = makeBasisVector(seed: 0)
        let otherVec = makeBasisVector(seed: 4)
        // Grey-zone vector strictly between overlapCosineThreshold (0.35) and ownerMediumThreshold (0.48).
        let greyVec = makeBlendedUnitVector(ownerVec, otherVec, weightA: 0.42, weightB: 0.9075)
        let greySim = SpeakerEmbeddingMath.cosineSimilarity(greyVec, ownerVec)
        XCTAssertGreaterThan(greySim, 0.35)
        XCTAssertLessThan(greySim, 0.48)

        let returnedVec = OSAllocatedUnfairLock(initialState: ownerVec)
        let backend = ClosureSpeakerEmbeddingBackend { _ in
            returnedVec.withLock { $0 }
        }
        let engine = SpeakerEmbeddingEngine(backend: backend)
        let profile = SpeakerEmbeddingEngine.LiveOwnerSpeakerProfile(
            prototypes: [ownerVec],
            ownerMediumThreshold: 0.48,
            overlapCosineThreshold: 0.35,
            noiseFloorRMS: 0.002
        )

        // 1. Near-field & far-field Owner (>= 600ms, sim >= 0.48) -> .owner.
        returnedVec.withLock { $0 = ownerVec }
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 600, rms: 0.06), ownerProfile: profile),
            .owner
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.008), ownerProfile: profile),
            .owner
        )

        // 2. High-confidence non-owner requires >= 1000ms (600-999ms stays .unknown, >= 1000ms -> .other).
        returnedVec.withLock { $0 = otherVec }
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 750, rms: 0.06), ownerProfile: profile),
            .unknown,
            "600-999ms non-owner clips must stay .unknown (preserving 1000ms guard)"
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 999, rms: 0.06), ownerProfile: profile),
            .unknown,
            "999ms clip must stay .unknown before hitting 1000ms floor"
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.06), ownerProfile: profile),
            .other
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.012), ownerProfile: profile),
            .other
        )
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.008), ownerProfile: profile),
            .other
        )

        // 2b. Dedicated nonOwnerHighConfidenceUpperBound (NOT overlapCosineThreshold) governs `.other`.
        let distinctBoundsProfile = SpeakerEmbeddingEngine.LiveOwnerSpeakerProfile(
            prototypes: [ownerVec],
            ownerMediumThreshold: 0.55,
            nonOwnerHighConfidenceUpperBound: 0.25,
            overlapCosineThreshold: 0.45,
            noiseFloorRMS: 0.002
        )
        let midBetweenBounds = makeBlendedUnitVector(ownerVec, otherVec, weightA: 0.35, weightB: 0.9367)
        XCTAssertGreaterThan(SpeakerEmbeddingMath.cosineSimilarity(midBetweenBounds, ownerVec), 0.25)
        XCTAssertLessThan(SpeakerEmbeddingMath.cosineSimilarity(midBetweenBounds, ownerVec), 0.45)
        returnedVec.withLock { $0 = midBetweenBounds }
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_200, rms: 0.06), ownerProfile: distinctBoundsProfile),
            .unknown,
            "Similarity above nonOwnerHighConfidenceUpperBound (0.25) must stay .unknown even when below overlapCosineThreshold (0.45)"
        )
        returnedVec.withLock { $0 = otherVec }
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_200, rms: 0.06), ownerProfile: distinctBoundsProfile),
            .other
        )

        // 3. Low-SNR noise floor (0.002 RMS against 0.002 floor -> ~0 dB SNR) MUST stay .unknown, never .other!
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.002), ownerProfile: profile),
            .unknown,
            "Invalid/low SNR audio must never be classified as high-confidence .other"
        )

        // 4. Grey-zone similarity (0.35 <= sim < 0.48) stays .unknown (never falsely blocks owner).
        returnedVec.withLock { $0 = greyVec }
        XCTAssertEqual(
            engine.evaluateLiveWindow(pcm24kMono: makePCM24kData(durationMs: 1_000, rms: 0.06), ownerProfile: profile),
            .unknown
        )

        // 5. Uncalibrated (empty owner profile) returns .unknown with ZERO backend calls, even on >= 2.0s audio.
        let uncalibratedCalls = OSAllocatedUnfairLock(initialState: 0)
        let countingEngine = SpeakerEmbeddingEngine(backend: ClosureSpeakerEmbeddingBackend { slice in
            uncalibratedCalls.withLock { $0 += 1 }
            let mean = slice.reduce(0.0, +) / Float(max(1, slice.count))
            return mean >= 0 ? ownerVec : otherVec
        })
        let uncalibrated = SpeakerEmbeddingEngine.LiveOwnerSpeakerProfile(prototypes: [], noiseFloorRMS: 0.002)
        var longMixed = makePCM24kData(durationMs: 1_250, rms: 0.06, dcOffset: 0.25)
        longMixed.append(makePCM24kData(durationMs: 1_250, rms: 0.06, dcOffset: -0.25))
        XCTAssertEqual(
            countingEngine.evaluateLiveWindow(pcm24kMono: longMixed, ownerProfile: uncalibrated),
            .unknown,
            "Uncalibrated >= 2.0s audio must return .unknown without emitting .overlap or running inference"
        )
        XCTAssertEqual(uncalibratedCalls.withLock { $0 }, 0)

        // 5b. Low-SNR room noise on >= 2.0s audio returns .unknown with ZERO backend calls (never false .overlap).
        var longLowSNR = makePCM24kData(durationMs: 1_250, rms: 0.002, dcOffset: 0.0)
        longLowSNR.append(makePCM24kData(durationMs: 1_250, rms: 0.002, dcOffset: 0.0))
        XCTAssertEqual(
            countingEngine.evaluateLiveWindow(pcm24kMono: longLowSNR, ownerProfile: profile),
            .unknown,
            "Low-SNR >= 2.0s room noise must bail out before multi-window overlap detection"
        )
        XCTAssertEqual(uncalibratedCalls.withLock { $0 }, 0)

        // 6. Non-zero-based Data.dropFirst(2) slice & odd trailing byte never crash and evaluate trailing 1.5s accurately.
        let signBackend = ClosureSpeakerEmbeddingBackend { slice in
            let mean = slice.reduce(0.0, +) / Float(max(1, slice.count))
            return mean >= 0 ? ownerVec : otherVec
        }
        let trailingEngine = SpeakerEmbeddingEngine(backend: signBackend)
        var pcm1800 = makePCM24kData(durationMs: 300, rms: 0.04, dcOffset: -0.30)
        pcm1800.append(makePCM24kData(durationMs: 1_500, rms: 0.06, dcOffset: 0.30))
        pcm1800.append(0x7F) // odd byte must not misalign Int16 decoding
        let sliced1800 = pcm1800.dropFirst(2) // non-zero startIndex!
        XCTAssertNotEqual(sliced1800.startIndex, 0)
        XCTAssertEqual(
            trailingEngine.evaluateLiveWindow(pcm24kMono: sliced1800, minDurationMs: 600.0, windowSeconds: 1.5, ownerProfile: profile),
            .owner
        )

        // Non-zero-based Data.dropFirst(2) slice on >= 2.0s multi-window path also succeeds without crashing.
        let slicedLongMixed = longMixed.dropFirst(2)
        XCTAssertNotEqual(slicedLongMixed.startIndex, 0)
        XCTAssertEqual(
            trailingEngine.evaluateLiveWindow(pcm24kMono: slicedLongMixed, minDurationMs: 600.0, windowSeconds: 1.5, ownerProfile: profile),
            .overlap
        )

        // 7. Trailing window extraction failure must return .unknown (never fall back to earlier windows).
        let windowIdx = OSAllocatedUnfairLock(initialState: 0)
        let failLastWindowBackend = ClosureSpeakerEmbeddingBackend { _ in
            let call = windowIdx.withLock { i -> Int in
                i += 1
                return i
            }
            // Windows 1 and 2 succeed as Owner; window 3 (strict trailing 1.5s) fails extraction.
            return call >= 3 ? nil : ownerVec
        }
        let failLastEngine = SpeakerEmbeddingEngine(backend: failLastWindowBackend)
        let consistent2500 = makePCM24kData(durationMs: 2_500, rms: 0.06, dcOffset: 0.25)
        XCTAssertEqual(
            failLastEngine.evaluateLiveWindow(pcm24kMono: consistent2500, minDurationMs: 600.0, windowSeconds: 1.5, ownerProfile: profile),
            .unknown,
            "Failed trailing window extraction must return .unknown rather than falling back to earlier windows"
        )
    }

    func testEvaluateLiveWindowDetectsMultiWindowOverlapAndSupportsStoreAndAsync() async throws {
        let ownerVec = makeBasisVector(seed: 0)
        let otherVec = makeBasisVector(seed: 5)
        XCTAssertLessThan(SpeakerEmbeddingMath.cosineSimilarity(ownerVec, otherVec), 0.1)

        // Positive DC mean -> Owner, Negative DC mean -> Other.
        let backend = ClosureSpeakerEmbeddingBackend { slice in
            let mean = slice.reduce(0.0, +) / Float(max(1, slice.count))
            return mean >= 0 ? ownerVec : otherVec
        }
        let engine = SpeakerEmbeddingEngine(backend: backend)

        let (storageURL, cleanup) = try makeTempStorageURL()
        defer { cleanup() }
        let store = SpeakerProfileStore(storageURL: storageURL, loadFromDisk: false)
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))

        // 1. Multi-window overlap: 1.25s Owner followed by 1.25s Other (total 2.5s >= 2.0s) -> .overlap!
        var overlappedPCM = makePCM24kData(durationMs: 1_250, rms: 0.06, dcOffset: 0.25)
        overlappedPCM.append(makePCM24kData(durationMs: 1_250, rms: 0.06, dcOffset: -0.25))
        let overlapHint = engine.evaluateLiveWindow(
            pcm24kMono: overlappedPCM,
            ownerProfile: store,
            deviceBucket: .builtInMic,
            noiseFloorRMS: 0.002
        )
        XCTAssertEqual(overlapHint, .overlap)

        // 2. Consistent 2.5s Owner -> .owner; consistent 2.5s Other -> .other.
        let consistentOwnerPCM = makePCM24kData(durationMs: 2_500, rms: 0.06, dcOffset: 0.25)
        XCTAssertEqual(
            engine.evaluateLiveWindow(
                pcm24kMono: consistentOwnerPCM,
                ownerProfile: store,
                deviceBucket: .builtInMic,
                noiseFloorRMS: 0.002
            ),
            .owner
        )

        let consistentOtherPCM = makePCM24kData(durationMs: 2_500, rms: 0.06, dcOffset: -0.25)
        let profileSnapshot = SpeakerEmbeddingEngine.LiveOwnerSpeakerProfile.from(
            store: store,
            deviceBucket: .builtInMic,
            noiseFloorRMS: 0.002
        )
        let asyncOtherHint = await engine.evaluateLiveWindowAsync(
            pcm24kMono: consistentOtherPCM,
            ownerProfile: profileSnapshot
        )
        XCTAssertEqual(asyncOtherHint, .other)

        // 3. Unavailable backend degrades cleanly to .unknown.
        let unavailableEngine = SpeakerEmbeddingEngine(backend: UnavailableSpeakerEmbeddingBackend())
        XCTAssertEqual(
            unavailableEngine.evaluateLiveWindow(pcm24kMono: consistentOwnerPCM, ownerProfile: profileSnapshot),
            .unknown
        )
    }
}
