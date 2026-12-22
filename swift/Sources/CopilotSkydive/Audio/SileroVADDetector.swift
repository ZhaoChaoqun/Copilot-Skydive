import CoreML
import Foundation

// MARK: - SpeechActivityDetector Protocol

/// Frame-level speech activity classification returned by a local neural VAD detector.
public struct SpeechActivityEvaluation: Sendable, Equatable {
    /// Predicted probability that the evaluated audio frame contains human speech in `[0, 1]`.
    public let probability: Float
    /// Hysteresis-applied speech decision (`probability >= startThreshold` when idle,
    /// `probability >= stopThreshold` when already speaking).
    public let isSpeech: Bool
    /// CoreML inference duration in milliseconds (0 when no complete 32 ms frame was due yet).
    public let inferenceMs: Double
    /// Human-readable detector identifier for telemetry.
    public let detectorName: String

    public init(
        probability: Float,
        isSpeech: Bool,
        inferenceMs: Double = 0.0,
        detectorName: String = "silero_vad"
    ) {
        self.probability = min(1.0, max(0.0, probability))
        self.isSpeech = isSpeech
        self.inferenceMs = max(0.0, inferenceMs)
        self.detectorName = detectorName
    }
}

/// Pluggable local frame-level voice activity detector consumed by `ClientEnergyVAD`
/// and dormant wake-up gating. Implementations must be thread-safe.
public protocol SpeechActivityDetector: AnyObject, Sendable {
    var name: String { get }

    /// Evaluates one 24 kHz mono little-endian PCM16 chunk and returns the latest speech
    /// probability and hysteresis decision, or `nil` if inference failed (triggering fallback).
    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation?

    /// Resets any internal streaming audio buffers and recurrent LSTM hidden/cell state.
    func reset()
}

// MARK: - SileroVADCoreMLDetector

/// On-device CoreML wrapper for Silero VAD Unified v6.0.0 (`silero_vad.mlmodelc`, MIT License).
///
/// Streams 24 kHz mono PCM16 chunks through an exact 3:2 linear resampler into 16 kHz 512-sample
/// (32 ms) frames prefixed with 64 context samples (`[1, 576]`), maintaining persistent LSTM
/// `hidden_state` / `cell_state` (`[1, 128]`) across consecutive chunks.
public final class SileroVADCoreMLDetector: SpeechActivityDetector, @unchecked Sendable {
    public static let inputSampleRate = 24_000
    public static let modelSampleRate = 16_000
    public static let frameSamples16k = 512
    public static let contextSamples16k = 64
    public static let windowSamples16k = contextSamples16k + frameSamples16k // 576
    public static let stateWidth = 128

    private static let pcm16Scale: Float = 1.0 / 32768.0
    private static let audioInputName = "audio_input"
    private static let hiddenStateInputName = "hidden_state"
    private static let cellStateInputName = "cell_state"
    private static let vadOutputName = "vad_output"
    private static let newHiddenStateOutputName = "new_hidden_state"
    private static let newCellStateOutputName = "new_cell_state"

    public let name = "silero_vad_coreml"
    public let modelURL: URL

    private let model: MLModel
    private let lock = NSLock()

    // Streaming resampler & LSTM state (protected by `lock`)
    private var pending24k: [Int16] = []
    private var pending16k: [Float] = []
    private var context16k: [Float] = [Float](repeating: 0.0, count: contextSamples16k)
    private var hiddenState: [Float] = [Float](repeating: 0.0, count: stateWidth)
    private var cellState: [Float] = [Float](repeating: 0.0, count: stateWidth)
    private var lastProbability: Float = 0.0

    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        self.model = try MLModel(contentsOf: modelURL, configuration: config)
        self.modelURL = modelURL
    }

    /// Resolves the compiled `silero_vad.mlmodelc` directory using the standard search order:
    /// 1. Explicit `SKYDIVE_SILERO_VAD_MODEL_PATH` environment override
    /// 2. App bundle resource `Contents/Resources/silero_vad.mlmodelc`
    /// 3. User cache `~/.copilot-skydive/models/silero_vad.mlmodelc`
    public static func resolveDefaultModelURL(config: EnvConfig = .shared) -> URL? {
        let fm = FileManager.default

        if let explicit = config.sileroVADModelPath, !explicit.isEmpty {
            let expanded = (explicit as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            if isValidCompiledModelDirectory(url, fileManager: fm) {
                return url
            }
        }

        if let bundled = Bundle.main.url(forResource: "silero_vad", withExtension: "mlmodelc"),
           isValidCompiledModelDirectory(bundled, fileManager: fm) {
            return bundled
        }

        let cached = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".copilot-skydive/models/silero_vad.mlmodelc", isDirectory: true)
        if isValidCompiledModelDirectory(cached, fileManager: fm) {
            return cached
        }

        return nil
    }

    /// Loads the default CoreML Silero VAD detector when enabled and present on disk.
    /// Returns `nil` cleanly (allowing energy fallback) when disabled via `SKYDIVE_SILERO_VAD=0`
    /// or when the model directory has not been installed yet.
    public static func loadDefaultIfAvailable(
        config: EnvConfig = .shared,
        telemetry: TelemetryLogger = .shared
    ) -> SileroVADCoreMLDetector? {
        guard config.sileroVADEnabled else {
            telemetry.logEvent("silero_vad.disabled", fields: [:])
            return nil
        }
        guard let url = resolveDefaultModelURL(config: config) else {
            telemetry.logEvent("silero_vad.unavailable", fields: [
                "reason": "model_not_found"
            ])
            return nil
        }
        do {
            let detector = try SileroVADCoreMLDetector(modelURL: url)
            telemetry.logEvent("silero_vad.loaded", fields: [
                "path": url.lastPathComponent
            ])
            return detector
        } catch {
            telemetry.logEvent("silero_vad.unavailable", fields: [
                "reason": error.localizedDescription
            ])
            return nil
        }
    }

    public func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.lock()
        defer { lock.unlock() }

        let sampleCount = pcm24kMono.count / 2
        guard sampleCount > 0 else {
            let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
            return SpeechActivityEvaluation(
                probability: lastProbability,
                isSpeech: lastProbability >= threshold,
                inferenceMs: 0.0,
                detectorName: name
            )
        }

        appendPCM24kAndResampleTo16k(pcm24kMono)

        var ranFrame = false
        var peakProbability: Float = 0.0
        var totalInferenceMs: Double = 0.0

        while pending16k.count >= Self.frameSamples16k {
            let frame = Array(pending16k.prefix(Self.frameSamples16k))
            pending16k.removeFirst(Self.frameSamples16k)

            guard let (prob, inferMs) = runSingleFrameInferenceLocked(frame16k: frame) else {
                return nil
            }
            ranFrame = true
            lastProbability = prob
            if prob > peakProbability {
                peakProbability = prob
            }
            totalInferenceMs += inferMs
        }

        let effectiveProbability = ranFrame ? peakProbability : lastProbability
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(
            probability: effectiveProbability,
            isSpeech: effectiveProbability >= threshold,
            inferenceMs: totalInferenceMs,
            detectorName: name
        )
    }

    /// Evaluates raw 16 kHz mono normalized Float32 audio directly (useful for unit tests and diagnostics).
    public func evaluate16kFloatFrame(_ frame512: [Float]) -> (probability: Float, inferenceMs: Double)? {
        guard frame512.count == Self.frameSamples16k else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return runSingleFrameInferenceLocked(frame16k: frame512)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        pending24k.removeAll(keepingCapacity: true)
        pending16k.removeAll(keepingCapacity: true)
        for i in 0..<context16k.count { context16k[i] = 0.0 }
        for i in 0..<hiddenState.count { hiddenState[i] = 0.0 }
        for i in 0..<cellState.count { cellState[i] = 0.0 }
        lastProbability = 0.0
    }

    // MARK: - Resampling & CoreML Inference

    /// Appends little-endian 24 kHz PCM16 bytes and converts every complete 3-sample group
    /// into 2 output samples at 16 kHz (`y[2k] = x[3k]`, `y[2k+1] = 0.5 * (x[3k+1] + x[3k+2])`),
    /// preserving any 1–2 trailing input samples across chunk boundaries.
    private func appendPCM24kAndResampleTo16k(_ pcm24kMono: Data) {
        let incomingCount = pcm24kMono.count / 2
        guard incomingCount > 0 else { return }

        pending24k.reserveCapacity(pending24k.count + incomingCount)
        pcm24kMono.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<incomingCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                pending24k.append(Int16(bitPattern: lo | hi))
            }
        }

        let groups = pending24k.count / 3
        guard groups > 0 else { return }

        let scale = Self.pcm16Scale
        let halfScale = scale * 0.5
        pending16k.reserveCapacity(pending16k.count + groups * 2)

        for g in 0..<groups {
            let base = g * 3
            let s0 = pending24k[base]
            let s1 = pending24k[base + 1]
            let s2 = pending24k[base + 2]
            pending16k.append(Float(s0) * scale)
            pending16k.append(Float(Int32(s1) + Int32(s2)) * halfScale)
        }

        let consumed = groups * 3
        pending24k.removeFirst(consumed)
    }

    private func runSingleFrameInferenceLocked(frame16k: [Float]) -> (probability: Float, inferenceMs: Double)? {
        do {
            let audioArray = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples16k)], dataType: .float32)
            let audioPtr = audioArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<Self.contextSamples16k {
                audioPtr[i] = context16k[i]
            }
            for i in 0..<Self.frameSamples16k {
                audioPtr[Self.contextSamples16k + i] = frame16k[i]
            }

            let hArray = try MLMultiArray(shape: [1, NSNumber(value: Self.stateWidth)], dataType: .float32)
            let hPtr = hArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<Self.stateWidth { hPtr[i] = hiddenState[i] }

            let cArray = try MLMultiArray(shape: [1, NSNumber(value: Self.stateWidth)], dataType: .float32)
            let cPtr = cArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<Self.stateWidth { cPtr[i] = cellState[i] }

            let provider = try MLDictionaryFeatureProvider(dictionary: [
                Self.audioInputName: MLFeatureValue(multiArray: audioArray),
                Self.hiddenStateInputName: MLFeatureValue(multiArray: hArray),
                Self.cellStateInputName: MLFeatureValue(multiArray: cArray)
            ])

            let startNanos = DispatchTime.now().uptimeNanoseconds
            let output = try model.prediction(from: provider)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000.0

            guard let probArray = output.featureValue(for: Self.vadOutputName)?.multiArrayValue,
                  probArray.count > 0 else {
                return nil
            }

            let rawProb = readFloat(from: probArray, index: 0)
            let clampedProb = rawProb.isFinite ? min(1.0, max(0.0, rawProb)) : 0.0

            if let newH = output.featureValue(for: Self.newHiddenStateOutputName)?.multiArrayValue,
               newH.count >= Self.stateWidth {
                copyFloats(from: newH, into: &hiddenState, count: Self.stateWidth)
            }
            if let newC = output.featureValue(for: Self.newCellStateOutputName)?.multiArrayValue,
               newC.count >= Self.stateWidth {
                copyFloats(from: newC, into: &cellState, count: Self.stateWidth)
            }

            // Advance 64-sample context tail from the end of this 512-sample frame.
            let tailStart = Self.frameSamples16k - Self.contextSamples16k
            for i in 0..<Self.contextSamples16k {
                context16k[i] = frame16k[tailStart + i]
            }

            return (clampedProb, elapsedMs)
        } catch {
            return nil
        }
    }

    private func readFloat(from array: MLMultiArray, index: Int) -> Float {
        switch array.dataType {
        case .float32:
            return array.dataPointer.assumingMemoryBound(to: Float.self)[index]
        case .double:
            return Float(array.dataPointer.assumingMemoryBound(to: Double.self)[index])
        default:
            return array[index].floatValue
        }
    }

    private func copyFloats(from array: MLMultiArray, into destination: inout [Float], count: Int) {
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { destination[i] = ptr[i] }
        case .double:
            let ptr = array.dataPointer.assumingMemoryBound(to: Double.self)
            for i in 0..<count { destination[i] = Float(ptr[i]) }
        default:
            for i in 0..<count { destination[i] = array[i].floatValue }
        }
    }

    private static func isValidCompiledModelDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let coremlData = url.appendingPathComponent("coremldata.bin").path
        let weights = url.appendingPathComponent("weights/weight.bin").path
        return fileManager.fileExists(atPath: coremlData) && fileManager.fileExists(atPath: weights)
    }
}
