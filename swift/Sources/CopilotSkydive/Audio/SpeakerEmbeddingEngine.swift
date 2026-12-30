import CoreML
import Foundation

// MARK: - Speaker Embedding Math & Resampling Helpers

/// Pure-Swift mathematical and DSP primitives for `FluidInference/campplus-coreml` v2
/// speaker embedding extraction and comparison.
public enum SpeakerEmbeddingMath {
    public static let sampleRate16k = 16_000
    public static let sampleRate24k = SmartTurnAudioResampler.inputSampleRate
    public static let minWaveformSamples = 400
    public static let maxWaveformSamples = 960_000
    public static let melBinCount = 80
    public static let minFeatureFrames = 32
    public static let maxFeatureFrames = 5_998
    public static let embeddingDimension = 192

    /// Decodes little-endian mono PCM16 bytes into `[Int16]`, safely handling arbitrary byte alignment.
    public static func decodeLittleEndianPCM16(_ data: Data) -> [Int16] {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }

        var samples = [Int16](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            samples.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                #if _endian(little)
                memcpy(dstBase, base, sampleCount * MemoryLayout<Int16>.stride)
                #else
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                for i in 0..<sampleCount {
                    let lo = UInt16(bytes[i * 2])
                    let hi = UInt16(bytes[i * 2 + 1]) << 8
                    dstBase[i] = Int16(bitPattern: lo | hi)
                }
                #endif
            }
        }
        return samples
    }

    /// Resamples 24 kHz mono `Int16` PCM samples to 16 kHz normalized `Float32` in `[-1.0, 1.0]`
    /// by reusing `SmartTurnAudioResampler`'s exact 3:2 linear interpolator.
    public static func resample24kPCM16To16kFloat(_ pcm24kMono: [Int16]) -> [Float] {
        SmartTurnAudioResampler.resample24kTo16kFloat(pcm24kMono)
    }

    /// Resamples little-endian 24 kHz mono PCM16 bytes to 16 kHz normalized `Float32` in `[-1.0, 1.0]`.
    public static func resample24kPCM16To16kFloat(pcm16Data: Data) -> [Float] {
        resample24kPCM16To16kFloat(decodeLittleEndianPCM16(pcm16Data))
    }

    /// Applies host-side per-utterance cepstral/fbank mean normalization across `0..<T` for each
    /// mel bin `0..<melBins` (default 80), matching FunASR / 3D-Speaker / FluidAudio CAM++ v2.
    ///
    /// - Parameters:
    ///   - features: Row-major `[T, melBins]` filterbank tensor flattened to `[Float]`.
    ///   - frameCount: Number of frames `T`. Must be `>= 32`; values `> 5998` are clamped to `5998`.
    ///   - melBins: Number of mel bins (default `80`).
    /// - Returns: Mean-normalized row-major `[clampedT, melBins]` array, or `nil` when `frameCount < 32`,
    ///   buffer dimensions are invalid, or any sample is non-finite.
    public static func meanNormalizeFbank(
        _ features: [Float],
        frameCount: Int,
        melBins: Int = melBinCount
    ) -> [Float]? {
        guard frameCount >= minFeatureFrames, melBins > 0 else {
            return nil
        }
        let activeFrames = min(frameCount, maxFeatureFrames)
        let requiredCount = activeFrames * melBins
        guard features.count >= requiredCount else {
            return nil
        }

        var sums = [Double](repeating: 0.0, count: melBins)
        for t in 0..<activeFrames {
            let rowOffset = t * melBins
            for b in 0..<melBins {
                let value = features[rowOffset + b]
                guard value.isFinite else { return nil }
                sums[b] += Double(value)
            }
        }

        let invFrames = 1.0 / Double(activeFrames)
        var means = [Float](repeating: 0.0, count: melBins)
        for b in 0..<melBins {
            means[b] = Float(sums[b] * invFrames)
        }

        var normalized = [Float](repeating: 0.0, count: requiredCount)
        for t in 0..<activeFrames {
            let rowOffset = t * melBins
            for b in 0..<melBins {
                normalized[rowOffset + b] = features[rowOffset + b] - means[b]
            }
        }
        return normalized
    }

    /// L2-normalizes a vector using `Double` norm accumulation.
    /// Returns `nil` when the vector is empty, contains non-finite values, or has near-zero norm.
    public static func l2Normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumSquares = 0.0
        for value in vector {
            guard value.isFinite else { return nil }
            let d = Double(value)
            sumSquares += d * d
        }
        let norm = sqrt(sumSquares)
        guard norm.isFinite, norm > 1e-12 else { return nil }

        let invNorm = Float(1.0 / norm)
        var result = [Float](repeating: 0.0, count: vector.count)
        for i in 0..<vector.count {
            result[i] = vector[i] * invNorm
        }
        return result
    }

    /// Computes cosine similarity in `[-1, 1]` between two equal-length vectors.
    /// Safe for both L2-normalized and unnormalized inputs (including tiny-magnitude vectors);
    /// returns `0` on mismatch or near-zero-norm vectors.
    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 0.0 }
        var dot = 0.0
        var normSqA = 0.0
        var normSqB = 0.0
        for i in 0..<lhs.count {
            let a = Double(lhs[i])
            let b = Double(rhs[i])
            guard a.isFinite, b.isFinite else { return 0.0 }
            dot += a * b
            normSqA += a * a
            normSqB += b * b
        }
        let magA = sqrt(normSqA)
        let magB = sqrt(normSqB)
        guard magA.isFinite, magB.isFinite, magA > 1e-12, magB > 1e-12 else { return 0.0 }
        let raw = (dot / magA) / magB
        guard raw.isFinite else { return 0.0 }
        return Float(min(1.0, max(-1.0, raw)))
    }

    /// Computes the L2-normalized element-wise mean of one or more equal-dimension embeddings.
    public static func averageEmbeddings(_ embeddings: [[Float]]) -> [Float]? {
        guard let first = embeddings.first, !first.isEmpty else { return nil }
        let dim = first.count
        var accum = [Double](repeating: 0.0, count: dim)
        var validCount = 0
        for emb in embeddings where emb.count == dim {
            var allFinite = true
            for i in 0..<dim where !emb[i].isFinite {
                allFinite = false
                break
            }
            guard allFinite else { continue }
            for i in 0..<dim {
                accum[i] += Double(emb[i])
            }
            validCount += 1
        }
        guard validCount > 0 else { return nil }
        let inv = 1.0 / Double(validCount)
        let mean = accum.map { Float($0 * inv) }
        return l2Normalize(mean) ?? l2Normalize(first)
    }
}

// MARK: - SpeakerEmbeddingBackend Protocol & CoreML Implementation

/// Injectable backend protocol for CAM++ speaker embedding inference.
/// Unit tests inject deterministic mocks without requiring compiled `.mlmodelc` bundles on CI.
public protocol SpeakerEmbeddingBackend: Sendable {
    /// Indicates whether this backend can perform inference right now.
    var isAvailable: Bool { get }

    /// Extracts a 192-d speaker embedding from 16 kHz mono normalized `Float32` audio in `[-1, 1]`.
    /// Returns `nil` when unavailable, the audio is too short (`< 400` samples / `< 32` fbank frames),
    /// or CoreML inference fails.
    func extractEmbedding(waveform16k: [Float]) -> [Float]?
}

/// Deterministic closure-backed `SpeakerEmbeddingBackend` for unit tests and custom providers.
public final class ClosureSpeakerEmbeddingBackend: SpeakerEmbeddingBackend, @unchecked Sendable {
    public let isAvailable: Bool
    private let extractor: @Sendable ([Float]) -> [Float]?

    public init(
        isAvailable: Bool = true,
        extractor: @escaping @Sendable ([Float]) -> [Float]?
    ) {
        self.isAvailable = isAvailable
        self.extractor = extractor
    }

    public func extractEmbedding(waveform16k: [Float]) -> [Float]? {
        guard isAvailable else { return nil }
        return extractor(waveform16k)
    }
}

/// Unavailable stub backend returned when CAM++ v2 models are absent or disabled via configuration.
public struct UnavailableSpeakerEmbeddingBackend: SpeakerEmbeddingBackend, Sendable {
    public var isAvailable: Bool { false }
    public init() {}
    public func extractEmbedding(waveform16k: [Float]) -> [Float]? { nil }
}

/// Thread-safe, lazily-loaded CoreML backend for `FluidInference/campplus-coreml` v2:
/// 1. `CamPlusPreprocessor_v2.mlmodelc` (`MLComputeUnits.cpuOnly`):
///    `"waveform"` `Float32 [1, N]` (`N ∈ [400, 960000]`, scaled to Kaldi int16 range `[-32768, 32768]`) → `"features"` `Float32 [1, T, 80]`
/// 2. Host per-utterance mean normalization across `0..<T` per mel bin (`T ∈ [32, 5998]`, reject `T < 32`)
/// 3. `CamPlusPlus_v2.mlmodelc` (`MLComputeUnits.cpuAndGPU` / `.all`, configurable):
///    `"feats"` `Float32 [1, T, 80]` → `"embedding"` `Float32 [1, 192]` → L2-normalized.
public final class CoreMLSpeakerEmbeddingBackend: SpeakerEmbeddingBackend, @unchecked Sendable {
    public static let preprocessorModelName = "CamPlusPreprocessor_v2"
    public static let embedderModelName = "CamPlusPlus_v2"
    public static let preprocessorInputName = "waveform"
    public static let preprocessorOutputName = "features"
    public static let embedderInputName = "feats"
    public static let embedderOutputName = "embedding"
    /// Kaldi int16 waveform amplitude scale required by `CamPlusPreprocessor_v2.mlmodelc`, whose
    /// STFT convolution weights embed `1 / 32768` (matching upstream FluidAudio `CampPlusEmbedder`).
    public static let preprocessorWaveformScale: Float = 32_768.0

    /// Clamps a normalized `[-1.0, 1.0]` sample (mapping non-finite values to `0.0`) and scales
    /// it to Kaldi int16 range (`[-32768.0, 32768.0]`) for `CamPlusPreprocessor_v2`.
    public static func scaledPreprocessorSample(_ sample: Float) -> Float {
        let clamped: Float = sample.isFinite ? min(1.0, max(-1.0, sample)) : 0.0
        return clamped * preprocessorWaveformScale
    }

    /// Builds the `Float32 [1, clampedCount]` `MLMultiArray` fed to `CamPlusPreprocessor_v2`'s
    /// `"waveform"` input, retaining the trailing `maxWaveformSamples` (60 s) when longer and
    /// scaling normalized `[-1.0, 1.0]` samples by `preprocessorWaveformScale` (`32_768.0`).
    internal static func makePreprocessorWaveformArray(from waveform16k: [Float]) -> MLMultiArray? {
        guard waveform16k.count >= SpeakerEmbeddingMath.minWaveformSamples else {
            return nil
        }

        let clampedCount = min(waveform16k.count, SpeakerEmbeddingMath.maxWaveformSamples)
        let startOffset = waveform16k.count - clampedCount

        guard let waveformArray = try? MLMultiArray(
            shape: [1, NSNumber(value: clampedCount)],
            dataType: .float32
        ) else {
            return nil
        }

        let waveformPtr = waveformArray.dataPointer.assumingMemoryBound(to: Float.self)
        let waveformStride = waveformArray.strides.last?.intValue ?? 1
        for i in 0..<clampedCount {
            let sample = waveform16k[startOffset + i]
            waveformPtr[i * waveformStride] = scaledPreprocessorSample(sample)
        }
        return waveformArray
    }

    public let preprocessorURL: URL
    public let embedderURL: URL
    public let embedderComputeUnits: MLComputeUnits

    /// Microsecond lock protecting only in-memory availability flags and compiled model pointers.
    /// Never held during `MLModel(contentsOf:)` compilation or `prediction(from:)` inference so
    /// `isAvailable` checks from MainActor / AudioEngine never block.
    private let stateLock = NSLock()
    /// Serializes CoreML model compilation and prediction calls independently of `stateLock`.
    private let inferenceLock = NSLock()
    private var preprocessorModel: MLModel?
    private var embedderModel: MLModel?
    private var loadFailed = false

    public init(
        preprocessorURL: URL,
        embedderURL: URL,
        embedderComputeUnits: MLComputeUnits = .cpuAndGPU
    ) {
        self.preprocessorURL = preprocessorURL
        self.embedderURL = embedderURL
        self.embedderComputeUnits = embedderComputeUnits
    }

    public var isAvailable: Bool {
        stateLock.lock()
        let failed = loadFailed
        let loaded = (preprocessorModel != nil && embedderModel != nil)
        stateLock.unlock()
        if failed { return false }
        if loaded { return true }
        return Self.isValidCompiledModelDirectory(preprocessorURL)
            && Self.isValidCompiledModelDirectory(embedderURL)
    }

    /// Resolves `(CamPlusPreprocessor_v2.mlmodelc, CamPlusPlus_v2.mlmodelc)` in priority order:
    /// 1. `SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR`
    /// 2. App bundle resources (`Bundle.main`)
    /// 3. `SKYDIVE_MODELS_DIR`
    /// 4. `~/.copilot-skydive/models`
    ///
    /// Returns `nil` cleanly when disabled (`SKYDIVE_SPEAKER_EMBEDDING=0`) or either bundle is missing.
    public static func resolveDefaultModelURLs(
        config: EnvConfig = .shared,
        bundle: Bundle = .main,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> (preprocessor: URL, embedder: URL)? {
        guard config.speakerEmbeddingEnabled else {
            return nil
        }

        if let explicitDir = config.speakerEmbeddingModelsDir {
            let expanded = (explicitDir as NSString).expandingTildeInPath
            let root = URL(fileURLWithPath: expanded, isDirectory: true)
            if let pair = modelPair(in: root) {
                return pair
            }
        }

        if let bundlePrep = bundle.url(forResource: preprocessorModelName, withExtension: "mlmodelc"),
           let bundleEmbed = bundle.url(forResource: embedderModelName, withExtension: "mlmodelc"),
           isValidCompiledModelDirectory(bundlePrep),
           isValidCompiledModelDirectory(bundleEmbed) {
            return (bundlePrep, bundleEmbed)
        }

        if let rawModelsDir = config["SKYDIVE_MODELS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawModelsDir.isEmpty {
            let expanded = (rawModelsDir as NSString).expandingTildeInPath
            let root = URL(fileURLWithPath: expanded, isDirectory: true)
            if let pair = modelPair(in: root) {
                return pair
            }
        }

        let defaultRoot = homeDirectory.appendingPathComponent(".copilot-skydive/models", isDirectory: true)
        if let pair = modelPair(in: defaultRoot) {
            return pair
        }

        return nil
    }

    /// Eagerly loads CoreML models on demand (thread-safe). Returns `true` if both models are ready.
    @discardableResult
    public func ensureModelsLoaded() -> Bool {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        return ensureModelsLoadedUnderInferenceLock() != nil
    }

    public func extractEmbedding(waveform16k: [Float]) -> [Float]? {
        guard waveform16k.count >= SpeakerEmbeddingMath.minWaveformSamples else {
            return nil
        }

        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        guard let (preprocessor, embedder) = ensureModelsLoadedUnderInferenceLock() else {
            return nil
        }

        // Clamp sample count to [400, 960_000] (retaining trailing 60 s if longer) and scale
        // normalized [-1.0, 1.0] samples to Kaldi int16 range (* 32768.0) for CamPlusPreprocessor_v2.
        guard let waveformArray = Self.makePreprocessorWaveformArray(from: waveform16k) else {
            return nil
        }

        guard let prepProvider = try? MLDictionaryFeatureProvider(dictionary: [
            Self.preprocessorInputName: MLFeatureValue(multiArray: waveformArray)
        ]),
        let prepOutput = try? preprocessor.prediction(from: prepProvider),
        let featuresArray = prepOutput.featureValue(for: Self.preprocessorOutputName)?.multiArrayValue else {
            return nil
        }

        guard let (rawFeatures, frameCount, melBins) = Self.extractFbankTensor(from: featuresArray),
              melBins == SpeakerEmbeddingMath.melBinCount,
              frameCount >= SpeakerEmbeddingMath.minFeatureFrames,
              let normalizedFbank = SpeakerEmbeddingMath.meanNormalizeFbank(
                  rawFeatures,
                  frameCount: frameCount,
                  melBins: melBins
              ) else {
            return nil
        }

        let activeFrames = min(frameCount, SpeakerEmbeddingMath.maxFeatureFrames)
        guard let featsArray = try? MLMultiArray(
            shape: [1, NSNumber(value: activeFrames), NSNumber(value: melBins)],
            dataType: .float32
        ) else {
            return nil
        }

        let featsPtr = featsArray.dataPointer.assumingMemoryBound(to: Float.self)
        let featsStrideT = featsArray.strides.count >= 2 ? featsArray.strides[1].intValue : melBins
        let featsStrideM = featsArray.strides.count >= 3 ? featsArray.strides[2].intValue : 1
        if featsStrideT == melBins && featsStrideM == 1 {
            normalizedFbank.withUnsafeBufferPointer { src in
                guard let srcBase = src.baseAddress else { return }
                memcpy(featsPtr, srcBase, activeFrames * melBins * MemoryLayout<Float>.stride)
            }
        } else {
            for t in 0..<activeFrames {
                let srcRow = t * melBins
                let dstRow = t * featsStrideT
                for b in 0..<melBins {
                    featsPtr[dstRow + b * featsStrideM] = normalizedFbank[srcRow + b]
                }
            }
        }

        guard let embedProvider = try? MLDictionaryFeatureProvider(dictionary: [
            Self.embedderInputName: MLFeatureValue(multiArray: featsArray)
        ]),
        let embedOutput = try? embedder.prediction(from: embedProvider),
        let embeddingArray = embedOutput.featureValue(for: Self.embedderOutputName)?.multiArrayValue,
        let rawEmbedding = Self.extractEmbeddingVector(from: embeddingArray),
        rawEmbedding.count == SpeakerEmbeddingMath.embeddingDimension else {
            return nil
        }

        return SpeakerEmbeddingMath.l2Normalize(rawEmbedding)
    }

    private func ensureModelsLoadedUnderInferenceLock() -> (MLModel, MLModel)? {
        stateLock.lock()
        if loadFailed {
            stateLock.unlock()
            return nil
        }
        if let prep = preprocessorModel, let embed = embedderModel {
            stateLock.unlock()
            return (prep, embed)
        }
        stateLock.unlock()

        guard Self.isValidCompiledModelDirectory(preprocessorURL),
              Self.isValidCompiledModelDirectory(embedderURL) else {
            stateLock.lock()
            loadFailed = true
            stateLock.unlock()
            return nil
        }

        do {
            let prepConfig = MLModelConfiguration()
            // FluidAudio CAM++ v2 spec: preprocessor runs on FP32 CPU for exact Kaldi Povey fbank fidelity.
            prepConfig.computeUnits = .cpuOnly
            let prep = try MLModel(contentsOf: preprocessorURL, configuration: prepConfig)

            let embedConfig = MLModelConfiguration()
            embedConfig.computeUnits = embedderComputeUnits
            let embed = try MLModel(contentsOf: embedderURL, configuration: embedConfig)

            stateLock.lock()
            self.preprocessorModel = prep
            self.embedderModel = embed
            stateLock.unlock()
            return (prep, embed)
        } catch {
            stateLock.lock()
            self.loadFailed = true
            stateLock.unlock()
            return nil
        }
    }

    private static func extractFbankTensor(from array: MLMultiArray) -> (values: [Float], frames: Int, melBins: Int)? {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let frames: Int
        let melBins: Int
        let strideT: Int
        let strideM: Int

        if dims.count == 3 && dims[0] == 1 {
            frames = dims[1]
            melBins = dims[2]
            strideT = strides[1]
            strideM = strides[2]
        } else if dims.count == 2 {
            frames = dims[0]
            melBins = dims[1]
            strideT = strides[0]
            strideM = strides[1]
        } else {
            return nil
        }

        guard frames > 0, melBins > 0 else { return nil }
        var output = [Float](repeating: 0.0, count: frames * melBins)

        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            if strideT == melBins && strideM == 1 {
                output.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    memcpy(dstBase, ptr, frames * melBins * MemoryLayout<Float>.stride)
                }
            } else {
                for t in 0..<frames {
                    let srcRow = t * strideT
                    let dstRow = t * melBins
                    for b in 0..<melBins {
                        output[dstRow + b] = ptr[srcRow + b * strideM]
                    }
                }
            }
        case .double:
            let ptr = array.dataPointer.assumingMemoryBound(to: Double.self)
            for t in 0..<frames {
                let srcRow = t * strideT
                let dstRow = t * melBins
                for b in 0..<melBins {
                    output[dstRow + b] = Float(ptr[srcRow + b * strideM])
                }
            }
        default:
            for t in 0..<frames {
                let dstRow = t * melBins
                for b in 0..<melBins {
                    let index: [NSNumber] = dims.count == 3
                        ? [0, NSNumber(value: t), NSNumber(value: b)]
                        : [NSNumber(value: t), NSNumber(value: b)]
                    output[dstRow + b] = array[index].floatValue
                }
            }
        }
        return (output, frames, melBins)
    }

    private static func extractEmbeddingVector(from array: MLMultiArray) -> [Float]? {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let count: Int
        let stride: Int

        if dims.count == 2 && dims[0] == 1 {
            count = dims[1]
            stride = strides[1]
        } else if dims.count == 1 {
            count = dims[0]
            stride = strides[0]
        } else {
            return nil
        }

        guard count > 0 else { return nil }
        var output = [Float](repeating: 0.0, count: count)

        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                output[i] = ptr[i * stride]
            }
        case .double:
            let ptr = array.dataPointer.assumingMemoryBound(to: Double.self)
            for i in 0..<count {
                output[i] = Float(ptr[i * stride])
            }
        default:
            for i in 0..<count {
                let index: [NSNumber] = dims.count == 2
                    ? [0, NSNumber(value: i)]
                    : [NSNumber(value: i)]
                output[i] = array[index].floatValue
            }
        }
        return output
    }

    private static func modelPair(in root: URL) -> (preprocessor: URL, embedder: URL)? {
        let prep = root.appendingPathComponent("\(preprocessorModelName).mlmodelc", isDirectory: true)
        let embed = root.appendingPathComponent("\(embedderModelName).mlmodelc", isDirectory: true)
        guard isValidCompiledModelDirectory(prep), isValidCompiledModelDirectory(embed) else {
            return nil
        }
        return (prep, embed)
    }

    public static func isValidCompiledModelDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let coremlData = url.appendingPathComponent("coremldata.bin").path
        let weightsBin = url.appendingPathComponent("weights/weight.bin").path
        return fm.fileExists(atPath: coremlData) && fm.fileExists(atPath: weightsBin)
    }
}

// MARK: - Dynamic Near-Field Proximity Estimator

/// Acoustic proximity classification derived dynamically from SNR and direct-to-reverberant proxy.
public enum AcousticProximityBand: String, Codable, Sendable, Equatable {
    case near
    case mid
    case far
    case unknown
}

/// Dynamic near-field proximity summary computed relative to the live ambient noise floor
/// rather than a hardcoded flat RMS threshold.
public struct AcousticProximityMetrics: Sendable, Equatable, Codable {
    /// Active voiced speech SNR relative to the rolling ambient noise-floor RMS, in dB.
    public let snrDB: Double
    /// Active voiced speech linear RMS in `[0, 1]`.
    public let speechRMS: Double
    /// Effective rolling ambient noise-floor linear RMS used as the SNR denominator.
    public let noiseFloorRMS: Double
    /// Spectral/envelope direct-to-reverberant ratio proxy in dB (higher = crisper, drier near-field speech).
    public let drrProxyDB: Double
    /// Discrete proximity band (`.near` / `.mid` / `.far` / `.unknown`).
    public let proximity: AcousticProximityBand

    public static let unknown = AcousticProximityMetrics(
        snrDB: 0.0,
        speechRMS: 0.0,
        noiseFloorRMS: 0.0,
        drrProxyDB: 0.0,
        proximity: .unknown
    )

    public init(
        snrDB: Double,
        speechRMS: Double,
        noiseFloorRMS: Double,
        drrProxyDB: Double,
        proximity: AcousticProximityBand
    ) {
        self.snrDB = snrDB
        self.speechRMS = speechRMS
        self.noiseFloorRMS = noiseFloorRMS
        self.drrProxyDB = drrProxyDB
        self.proximity = proximity
    }
}

/// Thread-safe rolling ambient noise-floor tracker and dynamic proximity estimator.
/// Never relies on a hardcoded flat speech RMS threshold: proximity scales naturally across
/// ultra-quiet rooms (`floor ~ 0.001`), typical MacBook desks (`floor ~ 0.002`), and noisy offices (`floor ~ 0.02+`).
public final class AcousticProximityEstimator: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Downward EMA smoothing factor when ambient noise drops (fast adaptation to quiet room).
        public var noiseFloorDownAlpha: Double
        /// Upward EMA smoothing factor when ambient noise rises (slow adaptation resists speech leakage).
        public var noiseFloorUpAlpha: Double
        /// Initial ambient noise floor used only before the first ambient frame is observed.
        public var initialNoiseFloorRMS: Double
        /// Minimum numeric floor to prevent `log10(0)` division instabilities.
        public var minNumericFloorRMS: Double
        /// Minimum SNR (dB) for `.near` when DRR proxy is healthy (`>= nearMinDRRProxyDB`).
        public var nearMinSNRDB: Double
        /// High-SNR `.near` override (dB) for strong direct signals even with low-modulation envelopes.
        public var nearStrongSNRDB: Double
        /// Minimum DRR proxy (dB) paired with `nearMinSNRDB` for `.near`.
        public var nearMinDRRProxyDB: Double
        /// Minimum SNR (dB) for `.mid` when DRR proxy is `>= midMinDRRProxyDB`.
        public var midMinSNRDB: Double
        /// Minimum DRR proxy (dB) paired with `midMinSNRDB` for `.mid`.
        public var midMinDRRProxyDB: Double

        public static let `default` = Configuration()

        public init(
            noiseFloorDownAlpha: Double = 0.20,
            noiseFloorUpAlpha: Double = 0.04,
            initialNoiseFloorRMS: Double = 0.002,
            minNumericFloorRMS: Double = 1e-5,
            nearMinSNRDB: Double = 15.0,
            nearStrongSNRDB: Double = 22.0,
            nearMinDRRProxyDB: Double = 4.0,
            midMinSNRDB: Double = 8.0,
            midMinDRRProxyDB: Double = 2.0
        ) {
            self.noiseFloorDownAlpha = min(1.0, max(0.01, noiseFloorDownAlpha))
            self.noiseFloorUpAlpha = min(1.0, max(0.005, noiseFloorUpAlpha))
            self.initialNoiseFloorRMS = max(minNumericFloorRMS, initialNoiseFloorRMS)
            self.minNumericFloorRMS = max(1e-7, minNumericFloorRMS)
            self.nearMinSNRDB = nearMinSNRDB
            self.nearStrongSNRDB = nearStrongSNRDB
            self.nearMinDRRProxyDB = nearMinDRRProxyDB
            self.midMinSNRDB = midMinSNRDB
            self.midMinDRRProxyDB = midMinDRRProxyDB
        }
    }

    public let configuration: Configuration
    private let lock = NSLock()
    private var rollingNoiseFloorRMS: Double
    private var hasObservedAmbient = false

    public init(configuration: Configuration = .default) {
        self.configuration = configuration
        self.rollingNoiseFloorRMS = configuration.initialNoiseFloorRMS
    }

    /// Current rolling ambient noise-floor RMS estimate.
    public var currentNoiseFloorRMS: Double {
        lock.lock()
        defer { lock.unlock() }
        return rollingNoiseFloorRMS
    }

    /// Updates the rolling ambient noise floor with a single non-speech frame linear RMS.
    public func observeAmbientFrame(rms: Double) {
        guard rms.isFinite, rms >= 0.0 else { return }
        let clamped = max(configuration.minNumericFloorRMS, min(1.0, rms))
        lock.lock()
        defer { lock.unlock() }
        if !hasObservedAmbient {
            rollingNoiseFloorRMS = clamped
            hasObservedAmbient = true
            return
        }
        let alpha = clamped < rollingNoiseFloorRMS
            ? configuration.noiseFloorDownAlpha
            : configuration.noiseFloorUpAlpha
        rollingNoiseFloorRMS = (1.0 - alpha) * rollingNoiseFloorRMS + alpha * clamped
    }

    /// Updates the rolling ambient noise floor directly from a non-speech 16 kHz Float32 frame.
    public func observeAmbientWaveform16k(_ samples: [Float]) {
        guard let rms = Self.computeRMS(samples) else { return }
        observeAmbientFrame(rms: rms)
    }

    /// Updates the rolling ambient noise floor directly from a non-speech 24 kHz mono PCM16 chunk.
    public func observeAmbientPCM24k(_ pcm24kMono: [Int16]) {
        guard !pcm24kMono.isEmpty else { return }
        var sumSq = 0.0
        let scale = 1.0 / 32768.0
        for s in pcm24kMono {
            let v = Double(s) * scale
            sumSq += v * v
        }
        observeAmbientFrame(rms: sqrt(sumSq / Double(pcm24kMono.count)))
    }

    /// Resets the rolling noise floor tracker back to its initial uncalibrated state.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        rollingNoiseFloorRMS = configuration.initialNoiseFloorRMS
        hasObservedAmbient = false
    }

    /// Estimates dynamic SNR, direct-to-reverberant proxy (`drrProxyDB`), and proximity band
    /// for a voiced 16 kHz mono `Float32` utterance.
    public func estimate(
        voicedWaveform16k: [Float],
        noiseFloorRMSOverride: Double? = nil
    ) -> AcousticProximityMetrics {
        let floor = noiseFloorRMSOverride ?? currentNoiseFloorRMS
        return Self.computeMetrics(
            voicedWaveform16k: voicedWaveform16k,
            noiseFloorRMS: floor,
            configuration: configuration
        )
    }

    /// Estimates dynamic proximity metrics from 24 kHz mono `Int16` PCM audio.
    public func estimate(
        voicedPCM24k: [Int16],
        noiseFloorRMSOverride: Double? = nil
    ) -> AcousticProximityMetrics {
        let waveform16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(voicedPCM24k)
        return estimate(voicedWaveform16k: waveform16k, noiseFloorRMSOverride: noiseFloorRMSOverride)
    }

    /// Pure stateless estimator computing dynamic `snrDB`, `drrProxyDB`, and `.near`/`.mid`/`.far`/`.unknown`
    /// from a voiced 16 kHz Float32 waveform and an ambient noise-floor RMS estimate.
    public static func computeMetrics(
        voicedWaveform16k: [Float],
        noiseFloorRMS: Double,
        configuration: Configuration = .default
    ) -> AcousticProximityMetrics {
        // Require at least one 20 ms frame (320 samples @ 16 kHz).
        let frameSamples = 320
        guard voicedWaveform16k.count >= frameSamples,
              noiseFloorRMS.isFinite,
              noiseFloorRMS >= 0.0 else {
            return .unknown
        }

        let effectiveFloor = max(configuration.minNumericFloorRMS, noiseFloorRMS)
        let floorEnergy = effectiveFloor * effectiveFloor

        let frameCount = voicedWaveform16k.count / frameSamples
        var frameEnergies = [Double](repeating: 0.0, count: frameCount)
        var totalEnergy = 0.0
        var totalHighEnergy = 0.0
        var totalLowEnergy = 0.0
        var prevSample = 0.0

        for f in 0..<frameCount {
            let start = f * frameSamples
            var e = 0.0
            for i in start..<(start + frameSamples) {
                let raw = Double(voicedWaveform16k[i])
                let x = raw.isFinite ? raw : 0.0
                e += x * x

                // 1st-order difference high-pass vs moving-average low-pass for spectral clarity proxy.
                let hp = x - prevSample
                let lp = 0.5 * (x + prevSample)
                totalHighEnergy += hp * hp
                totalLowEnergy += lp * lp
                prevSample = x
            }
            let meanE = e / Double(frameSamples)
            frameEnergies[f] = meanE
            totalEnergy += meanE
        }

        let overallMeanEnergy = totalEnergy / Double(frameCount)
        let speechRMS = sqrt(overallMeanEnergy)
        guard speechRMS.isFinite, speechRMS > 1e-6 else {
            return .unknown
        }

        // Dynamic voiced SNR: active speech RMS relative to rolling ambient noise floor.
        let sortedEnergies = frameEnergies.sorted()
        // Use upper half of frames (active voiced peaks) blended with overall RMS so natural
        // brief inter-word dips don't under-report voiced speech level.
        let upperHalfStart = frameCount / 2
        let upperCount = max(1, frameCount - upperHalfStart)
        var upperSum = 0.0
        for i in upperHalfStart..<frameCount {
            upperSum += sortedEnergies[i]
        }
        let activeSpeechRMS = sqrt(upperSum / Double(upperCount))
        let snrDB = 20.0 * log10(max(activeSpeechRMS, 1e-9) / effectiveFloor)

        // Direct-to-reverberant proxy (`drrProxyDB`):
        // Combines (a) envelope peak-to-valley/floor directness (dry near-field speech has strong
        // syllable peaks over quiet valleys/floor; diffuse reverb fills valleys) and (b) spectral
        // high-to-low clarity bonus (distance + room reverb dampens direct high-frequency energy).
        let p90Idx = min(frameCount - 1, max(0, Int(Double(frameCount - 1) * 0.90)))
        let p15Idx = min(frameCount - 1, max(0, Int(Double(frameCount - 1) * 0.15)))
        let p90Energy = max(sortedEnergies[p90Idx], 1e-12)
        let p15Energy = max(sortedEnergies[p15Idx], 1e-12)

        // Reverberant/diffuse reference blends acoustic floor and lower-tail frame energy.
        let diffuseEnergy = max(floorEnergy, 0.25 * p15Energy + 0.75 * floorEnergy)
        let envelopeDirectDB = 10.0 * log10(p90Energy / diffuseEnergy)

        let spectralRatioDB = 10.0 * log10(max(totalHighEnergy, 1e-12) / max(totalLowEnergy, 1e-12))
        // Typical dry speech high/low ratio sits near -6 dB; clamp bonus/penalty to [-3, +3] dB.
        let spectralClarityAdjDB = min(3.0, max(-3.0, (spectralRatioDB + 6.0) * 0.25))
        let drrProxyDB = envelopeDirectDB + spectralClarityAdjDB

        let proximity: AcousticProximityBand
        if (snrDB >= configuration.nearMinSNRDB && drrProxyDB >= configuration.nearMinDRRProxyDB)
            || snrDB >= configuration.nearStrongSNRDB {
            proximity = .near
        } else if snrDB >= configuration.midMinSNRDB && drrProxyDB >= configuration.midMinDRRProxyDB {
            proximity = .mid
        } else {
            proximity = .far
        }

        return AcousticProximityMetrics(
            snrDB: snrDB,
            speechRMS: activeSpeechRMS,
            noiseFloorRMS: effectiveFloor,
            drrProxyDB: drrProxyDB,
            proximity: proximity
        )
    }

    private static func computeRMS(_ samples: [Float]) -> Double? {
        guard !samples.isEmpty else { return nil }
        var sumSq = 0.0
        for s in samples {
            guard s.isFinite else { return nil }
            let d = Double(s)
            sumSq += d * d
        }
        return sqrt(sumSq / Double(samples.count))
    }
}

// MARK: - Sliding-Window Overlap / Speaker-Change Analysis

/// Result of extracting an utterance speaker embedding along with optional multi-window
/// speaker-change / overlap detection (activated when `voicedDurationMs >= 2000`).
public struct SpeakerWindowAnalysis: Sendable, Equatable {
    /// Primary L2-normalized 192-d speaker embedding representing the utterance.
    public let primaryEmbedding: [Float]
    /// Number of windows that succeeded (`1` when `< 2000 ms`, up to `expectedWindowCount` when sliding window runs).
    public let windowCount: Int
    /// Total sliding windows scheduled for this utterance (`1` for single-pass utterances).
    public let expectedWindowCount: Int
    /// `true` iff every scheduled window succeeded without partial inference failure.
    /// When `false`, downstream enrollment MUST be blocked and scoring confidence MUST cap at `.low`.
    public let hasCompleteWindowCoverage: Bool
    /// Minimum cosine similarity across truly consecutive overlapping windows (`nil` when fewer than 2 adjacent pairs succeeded).
    public let minAdjacentCosine: Float?
    /// `true` when consecutive window cosine drops strictly below `overlapCosineThreshold` (default `0.35`).
    public let isMixedSpeaker: Bool
    /// Convenience alias matching downstream overlap terminology.
    public var overlapDetected: Bool { isMixedSpeaker }
    /// Verified active voiced speech duration in milliseconds (from VAD). Zero when caller omitted `voicedDurationMs`.
    public let voicedDurationMs: Int
    /// `true` iff `voicedDurationMs` was explicitly supplied by a real VAD rather than omitted.
    /// Prevents silence-padded waveforms from masquerading as long voiced speech during auto-enrollment.
    public let hasVerifiedVoicedDuration: Bool
    /// Total waveform duration in milliseconds (including any leading/trailing silence).
    public let audioDurationMs: Int
    /// Total inference wall-clock time in milliseconds.
    public let inferenceMs: Double

    public init(
        primaryEmbedding: [Float],
        windowCount: Int,
        expectedWindowCount: Int? = nil,
        hasCompleteWindowCoverage: Bool = true,
        minAdjacentCosine: Float?,
        isMixedSpeaker: Bool,
        voicedDurationMs: Int,
        hasVerifiedVoicedDuration: Bool = true,
        audioDurationMs: Int? = nil,
        inferenceMs: Double = 0.0
    ) {
        self.primaryEmbedding = primaryEmbedding
        self.windowCount = windowCount
        self.expectedWindowCount = max(windowCount, expectedWindowCount ?? windowCount)
        self.hasCompleteWindowCoverage = hasCompleteWindowCoverage
        self.minAdjacentCosine = minAdjacentCosine
        self.isMixedSpeaker = isMixedSpeaker
        self.voicedDurationMs = max(0, voicedDurationMs)
        self.hasVerifiedVoicedDuration = hasVerifiedVoicedDuration
        self.audioDurationMs = max(0, audioDurationMs ?? voicedDurationMs)
        self.inferenceMs = max(0.0, inferenceMs)
    }
}

// MARK: - SpeakerEmbeddingEngine

/// Thread-safe on-device CAM++ speaker embedding engine with:
/// - Lazy CoreML model resolution & graceful degradation (`isAvailable == false`) when models are absent;
/// - Injectable `SpeakerEmbeddingBackend` for 100% deterministic CI unit tests;
/// - 24 kHz PCM16 → 16 kHz Float32 resampling reusing `SmartTurnAudioResampler`;
/// - Sliding-window (`1.5 s` window, `0.75 s` stride) speaker-change / overlap detector for utterances `>= 2000 ms`;
/// - Dedicated background `DispatchQueue` async entry points so `AudioEngine`'s 24 kHz FIFO and ASR uplink never block.
public final class SpeakerEmbeddingEngine: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public static let defaultWindowDurationSeconds: Double = 1.5
        public static let defaultWindowStrideSeconds: Double = 0.75
        public static let defaultMinTailCoverageSeconds: Double = 0.35
        public static let maxWindowSeconds: Double = 60.0

        /// Minimum voiced duration (ms) to activate multi-window speaker-change detection (default `2000`).
        public var slidingWindowActivationMs: Int
        /// Sliding window duration in seconds (default `1.5`, clamped to `0.5...60.0`).
        public var windowDurationSeconds: Double
        /// Sliding window stride in seconds (default `0.75`, clamped to `0.1...60.0`).
        public var windowStrideSeconds: Double
        /// Minimum tail duration (seconds) required to append a tail-aligned final window when
        /// regular stride windows don't reach the utterance end (default `0.35`, clamped to `0.1...60.0`).
        public var minTailCoverageSeconds: Double
        /// Consecutive-window cosine similarity below which `overlapDetected` / `isMixedSpeaker` triggers (default `0.35`).
        public var overlapCosineThreshold: Float
        /// Compute units for `CamPlusPlus_v2.mlmodelc` (preprocessor always uses `.cpuOnly`).
        public var embedderComputeUnits: MLComputeUnits

        public static let `default` = Configuration()

        public init(
            slidingWindowActivationMs: Int = 2_000,
            windowDurationSeconds: Double = Configuration.defaultWindowDurationSeconds,
            windowStrideSeconds: Double = Configuration.defaultWindowStrideSeconds,
            minTailCoverageSeconds: Double = Configuration.defaultMinTailCoverageSeconds,
            overlapCosineThreshold: Float = EnvConfig.defaultSpeakerOverlapCosineThreshold,
            embedderComputeUnits: MLComputeUnits = .cpuAndGPU
        ) {
            self.slidingWindowActivationMs = max(500, slidingWindowActivationMs)
            self.windowDurationSeconds = Self.clampDurationSeconds(
                windowDurationSeconds,
                min: 0.5,
                max: Self.maxWindowSeconds,
                fallback: Self.defaultWindowDurationSeconds
            )
            self.windowStrideSeconds = Self.clampDurationSeconds(
                windowStrideSeconds,
                min: 0.1,
                max: Self.maxWindowSeconds,
                fallback: Self.defaultWindowStrideSeconds
            )
            self.minTailCoverageSeconds = Self.clampDurationSeconds(
                minTailCoverageSeconds,
                min: 0.1,
                max: Self.maxWindowSeconds,
                fallback: Self.defaultMinTailCoverageSeconds
            )
            let safeThreshold = overlapCosineThreshold.isFinite
                ? overlapCosineThreshold
                : EnvConfig.defaultSpeakerOverlapCosineThreshold
            self.overlapCosineThreshold = min(1.0, max(-1.0, safeThreshold))
            self.embedderComputeUnits = embedderComputeUnits
        }

        internal static func clampDurationSeconds(
            _ value: Double,
            min lower: Double,
            max upper: Double,
            fallback: Double
        ) -> Double {
            guard value.isFinite else { return fallback }
            return Swift.min(upper, Swift.max(lower, value))
        }
    }

    public let configuration: Configuration

    private let backend: SpeakerEmbeddingBackend
    private let inferenceLock = NSLock()
    private let inferenceQueue = DispatchQueue(
        label: "copilot.skydive.audio.speaker-embedding",
        qos: .utility
    )

    /// Indicates whether an embedding backend (CoreML models on disk or injected backend) is available.
    /// Never acquires `inferenceLock`, so MainActor / AudioEngine probes never stall on active inference.
    public var isAvailable: Bool {
        backend.isAvailable
    }

    /// Initializes the engine with an explicit injectable backend (used in deterministic tests or custom hosts).
    public init(
        backend: SpeakerEmbeddingBackend,
        configuration: Configuration = .default
    ) {
        self.backend = backend
        self.configuration = configuration
    }

    /// Initializes the engine lazily from default model paths (`SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR`,
    /// `Bundle.main`, `SKYDIVE_MODELS_DIR`, or `~/.copilot-skydive/models`).
    /// Never crashes or blocks if models are absent: degrades cleanly with `isAvailable == false`.
    public convenience init(
        config: EnvConfig = .shared,
        bundle: Bundle = .main,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        configuration: Configuration? = nil
    ) {
        let resolvedConfig = configuration ?? Configuration(
            overlapCosineThreshold: config.speakerOverlapCosineThreshold
        )
        if let urls = CoreMLSpeakerEmbeddingBackend.resolveDefaultModelURLs(
            config: config,
            bundle: bundle,
            homeDirectory: homeDirectory
        ) {
            let coreML = CoreMLSpeakerEmbeddingBackend(
                preprocessorURL: urls.preprocessor,
                embedderURL: urls.embedder,
                embedderComputeUnits: resolvedConfig.embedderComputeUnits
            )
            self.init(backend: coreML, configuration: resolvedConfig)
        } else {
            self.init(backend: UnavailableSpeakerEmbeddingBackend(), configuration: resolvedConfig)
        }
    }

    // MARK: - Math Convenience Forwarders

    /// Kaldi int16 waveform amplitude scale (`32_768.0`) applied when feeding `[-1.0, 1.0]` samples
    /// to `CamPlusPreprocessor_v2` (matching upstream FluidAudio `CampPlusEmbedder`).
    public static let preprocessorWaveformScale: Float = CoreMLSpeakerEmbeddingBackend.preprocessorWaveformScale

    /// Clamps a normalized `[-1.0, 1.0]` sample (mapping non-finite values to `0.0`) and scales
    /// it to Kaldi int16 range (`* 32_768.0`) for `CamPlusPreprocessor_v2`.
    public static func scaledPreprocessorSample(_ sample: Float) -> Float {
        CoreMLSpeakerEmbeddingBackend.scaledPreprocessorSample(sample)
    }

    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        SpeakerEmbeddingMath.cosineSimilarity(lhs, rhs)
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float]? {
        SpeakerEmbeddingMath.l2Normalize(vector)
    }

    public static func meanNormalizeFbank(
        _ features: [Float],
        frameCount: Int,
        melBins: Int = SpeakerEmbeddingMath.melBinCount
    ) -> [Float]? {
        SpeakerEmbeddingMath.meanNormalizeFbank(features, frameCount: frameCount, melBins: melBins)
    }

    // MARK: - Synchronous Thread-Safe Extraction

    /// Extracts an L2-normalized 192-d speaker embedding from 16 kHz mono `Float32` audio in `[-1, 1]`.
    public func extractEmbedding(waveform16k: [Float]) -> [Float]? {
        guard backend.isAvailable,
              waveform16k.count >= SpeakerEmbeddingMath.minWaveformSamples else {
            return nil
        }
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        guard let raw = backend.extractEmbedding(waveform16k: waveform16k),
              raw.count == SpeakerEmbeddingMath.embeddingDimension else {
            return nil
        }
        return SpeakerEmbeddingMath.l2Normalize(raw)
    }

    /// Extracts an L2-normalized 192-d speaker embedding from 24 kHz mono `Int16` PCM samples.
    public func extractEmbedding(pcm24kMono: [Int16]) -> [Float]? {
        let waveform16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm24kMono)
        return extractEmbedding(waveform16k: waveform16k)
    }

    /// Extracts an L2-normalized 192-d speaker embedding from little-endian 24 kHz mono PCM16 bytes.
    public func extractEmbedding(pcm24kMonoData: Data) -> [Float]? {
        let waveform16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm16Data: pcm24kMonoData)
        return extractEmbedding(waveform16k: waveform16k)
    }

    // MARK: - Sliding-Window Utterance Analysis

    /// Runs utterance speaker embedding extraction and, when `voicedDurationMs >= 2000` (or when
    /// `voicedDurationMs` is omitted on a long waveform for defensive overlap checking), runs
    /// overlapping `1.5 s` windows (`0.75 s` stride) to detect multi-speaker overlap / speaker switches.
    ///
    /// Note on `voicedDurationMs`: callers should pass real VAD-measured active speech duration.
    /// When `voicedDurationMs` is `nil`, `analysis.voicedDurationMs` is reported as `0` with
    /// `hasVerifiedVoicedDuration == false` so silence-padded buffers can never masquerade as long
    /// voiced speech for auto-enrollment or high-confidence scoring.
    public func analyzeUtterance(
        waveform16k: [Float],
        voicedDurationMs: Int? = nil
    ) -> SpeakerWindowAnalysis? {
        guard backend.isAvailable,
              waveform16k.count >= SpeakerEmbeddingMath.minWaveformSamples else {
            return nil
        }

        let start = CFAbsoluteTimeGetCurrent()
        let audioDurationMs = Int(
            (Double(waveform16k.count) * 1000.0 / Double(SpeakerEmbeddingMath.sampleRate16k)).rounded()
        )
        let hasVerifiedVoicedDuration = voicedDurationMs != nil
        let effectiveVoicedMs = max(0, voicedDurationMs ?? 0)
        // Use verified VAD duration when present; fall back to waveform duration ONLY for deciding
        // whether to run defensive multi-window overlap detection (never for enrollment eligibility).
        let overlapCheckDurationMs = hasVerifiedVoicedDuration ? effectiveVoicedMs : audioDurationMs

        let safeWindowSeconds = Configuration.clampDurationSeconds(
            configuration.windowDurationSeconds,
            min: 0.5,
            max: Configuration.maxWindowSeconds,
            fallback: Configuration.defaultWindowDurationSeconds
        )
        let safeStrideSeconds = Configuration.clampDurationSeconds(
            configuration.windowStrideSeconds,
            min: 0.1,
            max: Configuration.maxWindowSeconds,
            fallback: Configuration.defaultWindowStrideSeconds
        )
        let safeTailSeconds = Configuration.clampDurationSeconds(
            configuration.minTailCoverageSeconds,
            min: 0.1,
            max: Configuration.maxWindowSeconds,
            fallback: Configuration.defaultMinTailCoverageSeconds
        )

        let windowSamples = max(
            SpeakerEmbeddingMath.minWaveformSamples,
            Int((safeWindowSeconds * Double(SpeakerEmbeddingMath.sampleRate16k)).rounded())
        )
        let strideSamples = max(
            1,
            Int((safeStrideSeconds * Double(SpeakerEmbeddingMath.sampleRate16k)).rounded())
        )
        let minTailSamples = max(
            1,
            Int((safeTailSeconds * Double(SpeakerEmbeddingMath.sampleRate16k)).rounded())
        )

        // Short utterances (< 2000 ms) or waveforms shorter than a single sliding window run one pass.
        if overlapCheckDurationMs < configuration.slidingWindowActivationMs || waveform16k.count <= windowSamples {
            guard let embedding = extractEmbedding(waveform16k: waveform16k) else {
                return nil
            }
            let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return SpeakerWindowAnalysis(
                primaryEmbedding: embedding,
                windowCount: 1,
                expectedWindowCount: 1,
                hasCompleteWindowCoverage: true,
                minAdjacentCosine: nil,
                isMixedSpeaker: false,
                voicedDurationMs: effectiveVoicedMs,
                hasVerifiedVoicedDuration: hasVerifiedVoicedDuration,
                audioDurationMs: audioDurationMs,
                inferenceMs: elapsedMs
            )
        }

        let ranges = Self.computeSlidingWindowRanges(
            totalSamples: waveform16k.count,
            windowSamples: windowSamples,
            strideSamples: strideSamples,
            minTailSamples: minTailSamples
        )

        var slottedEmbeddings: [[Float]?] = []
        slottedEmbeddings.reserveCapacity(ranges.count)
        var validEmbeddings: [[Float]] = []
        validEmbeddings.reserveCapacity(ranges.count)

        inferenceLock.lock()
        for range in ranges {
            let slice = Array(waveform16k[range])
            if let raw = backend.extractEmbedding(waveform16k: slice),
               raw.count == SpeakerEmbeddingMath.embeddingDimension,
               let normalized = SpeakerEmbeddingMath.l2Normalize(raw) {
                slottedEmbeddings.append(normalized)
                validEmbeddings.append(normalized)
            } else {
                slottedEmbeddings.append(nil)
            }
        }
        inferenceLock.unlock()

        guard !validEmbeddings.isEmpty else {
            return nil
        }

        let hasCompleteCoverage = (validEmbeddings.count == ranges.count)

        // Only compare strictly consecutive window slots `(i, i + 1)` — never bridge across a failed window.
        var minAdjacent: Float?
        if slottedEmbeddings.count >= 2 {
            for i in 0..<(slottedEmbeddings.count - 1) {
                guard let left = slottedEmbeddings[i], let right = slottedEmbeddings[i + 1] else {
                    continue
                }
                let sim = SpeakerEmbeddingMath.cosineSimilarity(left, right)
                if let existing = minAdjacent {
                    if sim < existing { minAdjacent = sim }
                } else {
                    minAdjacent = sim
                }
            }
        }

        let safeOverlapThreshold = configuration.overlapCosineThreshold.isFinite
            ? min(1.0, max(-1.0, configuration.overlapCosineThreshold))
            : EnvConfig.defaultSpeakerOverlapCosineThreshold
        let isMixed: Bool = {
            guard let minCos = minAdjacent else { return false }
            return minCos < safeOverlapThreshold
        }()

        guard let primary = SpeakerEmbeddingMath.averageEmbeddings(validEmbeddings) else {
            return nil
        }

        let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        return SpeakerWindowAnalysis(
            primaryEmbedding: primary,
            windowCount: validEmbeddings.count,
            expectedWindowCount: ranges.count,
            hasCompleteWindowCoverage: hasCompleteCoverage,
            minAdjacentCosine: minAdjacent,
            isMixedSpeaker: isMixed,
            voicedDurationMs: effectiveVoicedMs,
            hasVerifiedVoicedDuration: hasVerifiedVoicedDuration,
            audioDurationMs: audioDurationMs,
            inferenceMs: elapsedMs
        )
    }

    /// Runs utterance speaker analysis directly from 24 kHz mono `Int16` PCM audio.
    public func analyzeUtterance(
        pcm24kMono: [Int16],
        voicedDurationMs: Int? = nil
    ) -> SpeakerWindowAnalysis? {
        let waveform16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm24kMono)
        return analyzeUtterance(waveform16k: waveform16k, voicedDurationMs: voicedDurationMs)
    }

    /// Runs utterance speaker analysis directly from little-endian 24 kHz mono PCM16 bytes.
    public func analyzeUtterance(
        pcm24kMonoData: Data,
        voicedDurationMs: Int? = nil
    ) -> SpeakerWindowAnalysis? {
        let waveform16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm16Data: pcm24kMonoData)
        return analyzeUtterance(waveform16k: waveform16k, voicedDurationMs: voicedDurationMs)
    }

    // MARK: - Non-Blocking Async API (Dedicated Background Queue)

    /// Executes utterance embedding & overlap analysis asynchronously on a dedicated background
    /// serial queue, guaranteeing zero blocking on `AudioEngine`'s 24 kHz FIFO or ASR uplink.
    public func analyzeUtteranceAsync(
        waveform16k: [Float],
        voicedDurationMs: Int? = nil
    ) async -> SpeakerWindowAnalysis? {
        await withCheckedContinuation { continuation in
            inferenceQueue.async { [self] in
                let result = self.analyzeUtterance(
                    waveform16k: waveform16k,
                    voicedDurationMs: voicedDurationMs
                )
                continuation.resume(returning: result)
            }
        }
    }

    /// Executes utterance embedding & overlap analysis asynchronously from 24 kHz mono `Int16` PCM.
    public func analyzeUtteranceAsync(
        pcm24kMono: [Int16],
        voicedDurationMs: Int? = nil
    ) async -> SpeakerWindowAnalysis? {
        await withCheckedContinuation { continuation in
            inferenceQueue.async { [self] in
                let result = self.analyzeUtterance(
                    pcm24kMono: pcm24kMono,
                    voicedDurationMs: voicedDurationMs
                )
                continuation.resume(returning: result)
            }
        }
    }

    // MARK: - Streaming Sliding-Window Live Speaker Hint

    /// Lightweight immutable snapshot of enrolled Owner voiceprints and acoustic thresholds
    /// consumed by `evaluateLiveWindow` without locking `SpeakerProfileStore` during inference.
    public struct LiveOwnerSpeakerProfile: Sendable, Equatable {
        public let prototypes: [[Float]]
        public let ownerMediumThreshold: Float
        public let nonOwnerHighConfidenceUpperBound: Float
        public let overlapCosineThreshold: Float?
        public let noiseFloorRMS: Double
        public let minValidSNRDB: Double

        public init(
            prototypes: [[Float]],
            ownerMediumThreshold: Float = EnvConfig.defaultSpeakerOwnerMediumThreshold,
            nonOwnerHighConfidenceUpperBound: Float = SpeakerProfileStore.Configuration.default.nonOwnerHighConfidenceUpperBound,
            overlapCosineThreshold: Float? = nil,
            noiseFloorRMS: Double = AcousticProximityEstimator.Configuration.default.initialNoiseFloorRMS,
            minValidSNRDB: Double = AcousticProximityEstimator.Configuration.default.midMinSNRDB
        ) {
            self.prototypes = prototypes
            self.ownerMediumThreshold = ownerMediumThreshold
            self.nonOwnerHighConfidenceUpperBound = nonOwnerHighConfidenceUpperBound
            self.overlapCosineThreshold = overlapCosineThreshold
            self.noiseFloorRMS = noiseFloorRMS
            self.minValidSNRDB = minValidSNRDB
        }

        public init(
            ownerPrototypes: [OwnerVoicePrototype],
            ownerMediumThreshold: Float = EnvConfig.defaultSpeakerOwnerMediumThreshold,
            nonOwnerHighConfidenceUpperBound: Float = SpeakerProfileStore.Configuration.default.nonOwnerHighConfidenceUpperBound,
            overlapCosineThreshold: Float? = nil,
            noiseFloorRMS: Double = AcousticProximityEstimator.Configuration.default.initialNoiseFloorRMS,
            minValidSNRDB: Double = AcousticProximityEstimator.Configuration.default.midMinSNRDB
        ) {
            self.init(
                prototypes: ownerPrototypes.map(\.embedding),
                ownerMediumThreshold: ownerMediumThreshold,
                nonOwnerHighConfidenceUpperBound: nonOwnerHighConfidenceUpperBound,
                overlapCosineThreshold: overlapCosineThreshold,
                noiseFloorRMS: noiseFloorRMS,
                minValidSNRDB: minValidSNRDB
            )
        }

        public static func from(
            store: SpeakerProfileStore,
            deviceBucket: AudioDeviceBucket,
            overlapCosineThreshold: Float? = nil,
            noiseFloorRMS: Double = AcousticProximityEstimator.Configuration.default.initialNoiseFloorRMS,
            minValidSNRDB: Double = AcousticProximityEstimator.Configuration.default.midMinSNRDB
        ) -> LiveOwnerSpeakerProfile {
            LiveOwnerSpeakerProfile(
                ownerPrototypes: store.ownerPrototypes(for: deviceBucket),
                ownerMediumThreshold: store.configuration.ownerMediumThreshold,
                nonOwnerHighConfidenceUpperBound: store.configuration.nonOwnerHighConfidenceUpperBound,
                overlapCosineThreshold: overlapCosineThreshold,
                noiseFloorRMS: noiseFloorRMS,
                minValidSNRDB: minValidSNRDB
            )
        }
    }

    /// Lightweight, thread-safe streaming speaker evaluator operating on accumulated 24 kHz mono PCM16.
    /// Evaluates the trailing `windowSeconds` (default `1.5s`) once at least `minDurationMs` (default `600ms`)
    /// has accumulated, plus multi-window overlap detection when `>= slidingWindowActivationMs` (`2000ms`):
    /// - Uncalibrated (`prototypes.isEmpty`), `< minDurationMs`, or trailing SNR `< minValidSNRDB` -> `.unknown` (0 inference calls)
    /// - Multi-window cosine drop (`minAdjacentCosine < overlapCosineThreshold`) -> `.overlap`
    /// - Trailing window extraction failure -> `.unknown` (never falls back to stale earlier windows)
    /// - Max cosine similarity against enrolled owner prototypes `>= ownerMediumThreshold` -> `.owner`
    /// - High-confidence non-owner (`>= 1000ms`, `similarity < nonOwnerHighConfidenceUpperBound`, valid SNR) -> `.other`
    /// - Otherwise -> `.unknown`
    public func evaluateLiveWindow(
        pcm24kMono: Data,
        minDurationMs: Double = 600.0,
        windowSeconds: Double = 1.5,
        ownerProfile: LiveOwnerSpeakerProfile
    ) -> LiveSpeakerHint {
        guard backend.isAvailable else { return .unknown }

        // Pre-check enrolled Owner prototypes FIRST before any resampling or CoreML inference.
        let normalizedPrototypes: [[Float]] = ownerProfile.prototypes.compactMap { vec in
            guard vec.count == SpeakerEmbeddingMath.embeddingDimension else { return nil }
            return SpeakerEmbeddingMath.l2Normalize(vec)
        }
        guard !normalizedPrototypes.isEmpty else { return .unknown }

        let totalSamples24k = pcm24kMono.count / 2
        guard totalSamples24k > 0 else { return .unknown }

        let totalDurationMs = (Double(totalSamples24k) * 1000.0) / Double(SpeakerEmbeddingMath.sampleRate24k)
        let effectiveMinMs = minDurationMs.isFinite ? max(0.0, minDurationMs) : 600.0
        guard totalDurationMs >= effectiveMinMs else { return .unknown }

        let safeWindowSec = Configuration.clampDurationSeconds(
            windowSeconds,
            min: 0.5,
            max: Configuration.maxWindowSeconds,
            fallback: Configuration.defaultWindowDurationSeconds
        )
        let safeOwnerMedium: Float = {
            let raw = ownerProfile.ownerMediumThreshold.isFinite
                ? ownerProfile.ownerMediumThreshold
                : EnvConfig.defaultSpeakerOwnerMediumThreshold
            return min(SpeakerProfileStore.Configuration.maxOwnerMediumThreshold, max(0.0, raw))
        }()
        let rawOverlap = ownerProfile.overlapCosineThreshold ?? configuration.overlapCosineThreshold
        let safeOverlapThreshold: Float = {
            let finite = rawOverlap.isFinite ? rawOverlap : EnvConfig.defaultSpeakerOverlapCosineThreshold
            return min(1.0, max(-1.0, finite))
        }()
        let rawNonOwner = ownerProfile.nonOwnerHighConfidenceUpperBound.isFinite
            ? ownerProfile.nonOwnerHighConfidenceUpperBound
            : SpeakerProfileStore.Configuration.default.nonOwnerHighConfidenceUpperBound
        let nonOwnerUpperBound = SpeakerProfileStore.Configuration.clampedNonOwnerUpperBound(
            rawNonOwner,
            ownerMediumThreshold: safeOwnerMedium
        )
        let safeNoiseFloor = (ownerProfile.noiseFloorRMS.isFinite && ownerProfile.noiseFloorRMS >= 0.0)
            ? ownerProfile.noiseFloorRMS
            : AcousticProximityEstimator.Configuration.default.initialNoiseFloorRMS
        let safeMinValidSNRDB = ownerProfile.minValidSNRDB.isFinite
            ? ownerProfile.minValidSNRDB
            : AcousticProximityEstimator.Configuration.default.midMinSNRDB

        // Anchor ALL byte indices to `pcm24kMono.startIndex` to support non-zero-based Data slices safely.
        let baseIndex = pcm24kMono.startIndex
        let alignedEndIndex = pcm24kMono.index(baseIndex, offsetBy: totalSamples24k * 2)
        let trailingSamples24k = min(
            totalSamples24k,
            max(1, Int((safeWindowSec * Double(SpeakerEmbeddingMath.sampleRate24k)).rounded()))
        )
        let trailingStartIndex = pcm24kMono.index(alignedEndIndex, offsetBy: -(trailingSamples24k * 2))
        let trailingSlice = pcm24kMono[trailingStartIndex..<alignedEndIndex]
        let trailing16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm16Data: trailingSlice)

        // Pre-check trailing dynamic SNR BEFORE multi-window overlap detection so room noise
        // never triggers false `.overlap` or wastes CoreML/ANE calls.
        let trailingProximity = AcousticProximityEstimator.computeMetrics(
            voicedWaveform16k: trailing16k,
            noiseFloorRMS: safeNoiseFloor
        )
        guard trailingProximity.proximity != .unknown,
              trailingProximity.snrDB.isFinite,
              trailingProximity.snrDB >= safeMinValidSNRDB else {
            return .unknown
        }

        // Preserve SpeakerProfileStore's 1000ms floor before classifying high-confidence `.other`.
        let allowOtherByDuration = totalDurationMs >= Double(SpeakerProfileStore.Configuration.hardFloorMinReliableVoicedMs)

        // Multi-window overlap check when accumulated audio reaches slidingWindowActivationMs (>= 2.0s).
        if totalDurationMs >= Double(configuration.slidingWindowActivationMs) {
            let maxSpanSeconds = max(
                safeWindowSec * 2.0,
                Double(configuration.slidingWindowActivationMs) / 1000.0
            )
            let spanSamples24k = min(
                totalSamples24k,
                max(trailingSamples24k, Int((maxSpanSeconds * Double(SpeakerEmbeddingMath.sampleRate24k)).rounded()))
            )
            let spanStartIndex = pcm24kMono.index(alignedEndIndex, offsetBy: -(spanSamples24k * 2))
            let spanSlice = pcm24kMono[spanStartIndex..<alignedEndIndex]
            let span16k = SpeakerEmbeddingMath.resample24kPCM16To16kFloat(pcm16Data: spanSlice)

            let windowSamples16k = max(
                SpeakerEmbeddingMath.minWaveformSamples,
                Int((safeWindowSec * Double(SpeakerEmbeddingMath.sampleRate16k)).rounded())
            )
            let strideSamples16k = max(1, windowSamples16k / 2)
            let safeTailSec = Configuration.clampDurationSeconds(
                configuration.minTailCoverageSeconds,
                min: 0.1,
                max: Configuration.maxWindowSeconds,
                fallback: Configuration.defaultMinTailCoverageSeconds
            )
            let minTailSamples16k = max(
                1,
                Int((safeTailSec * Double(SpeakerEmbeddingMath.sampleRate16k)).rounded())
            )

            if span16k.count > windowSamples16k {
                var ranges = Self.computeSlidingWindowRanges(
                    totalSamples: span16k.count,
                    windowSamples: windowSamples16k,
                    strideSamples: strideSamples16k,
                    minTailSamples: minTailSamples16k
                )
                // Always align the final window strictly to the trailing `windowSeconds` (1.5s).
                let strictTailRange = (span16k.count - windowSamples16k)..<span16k.count
                if ranges.last != strictTailRange {
                    ranges.append(strictTailRange)
                }

                if ranges.count >= 2 {
                    var slotted: [[Float]?] = []
                    slotted.reserveCapacity(ranges.count)
                    var validCount = 0

                    inferenceLock.lock()
                    for range in ranges {
                        let slice = Array(span16k[range])
                        if let raw = backend.extractEmbedding(waveform16k: slice),
                           raw.count == SpeakerEmbeddingMath.embeddingDimension,
                           let normalized = SpeakerEmbeddingMath.l2Normalize(raw) {
                            slotted.append(normalized)
                            validCount += 1
                        } else {
                            slotted.append(nil)
                        }
                    }
                    inferenceLock.unlock()

                    var minAdjacent: Float?
                    for i in 0..<(slotted.count - 1) {
                        guard let left = slotted[i], let right = slotted[i + 1] else { continue }
                        let sim = SpeakerEmbeddingMath.cosineSimilarity(left, right)
                        if let existing = minAdjacent {
                            if sim < existing { minAdjacent = sim }
                        } else {
                            minAdjacent = sim
                        }
                    }

                    if let minAdj = minAdjacent, minAdj < safeOverlapThreshold {
                        return .overlap
                    }

                    // Fail closed to .unknown if the trailing window itself failed extraction
                    // (never fall back to an earlier window's embedding).
                    guard let trailingEmbedding = slotted.last.flatMap({ $0 }) else {
                        return .unknown
                    }

                    let hasCompleteCoverage = (validCount == ranges.count)
                    return Self.classifyLiveSpeakerHint(
                        embedding: trailingEmbedding,
                        normalizedPrototypes: normalizedPrototypes,
                        ownerMediumThreshold: safeOwnerMedium,
                        nonOwnerUpperBound: nonOwnerUpperBound,
                        allowNonOwnerClassification: allowOtherByDuration && hasCompleteCoverage
                    )
                }
            }
        }

        // Single trailing-window path (`minDurationMs ..< slidingWindowActivationMs`, or shorter than 2 windows).
        guard let embedding = extractEmbedding(waveform16k: trailing16k) else {
            return .unknown
        }

        return Self.classifyLiveSpeakerHint(
            embedding: embedding,
            normalizedPrototypes: normalizedPrototypes,
            ownerMediumThreshold: safeOwnerMedium,
            nonOwnerUpperBound: nonOwnerUpperBound,
            allowNonOwnerClassification: allowOtherByDuration
        )
    }

    /// Convenience overload reading enrolled prototypes and thresholds from `SpeakerProfileStore`.
    public func evaluateLiveWindow(
        pcm24kMono: Data,
        minDurationMs: Double = 600.0,
        windowSeconds: Double = 1.5,
        ownerProfile store: SpeakerProfileStore,
        deviceBucket: AudioDeviceBucket,
        noiseFloorRMS: Double = AcousticProximityEstimator.Configuration.default.initialNoiseFloorRMS
    ) -> LiveSpeakerHint {
        let snapshot = LiveOwnerSpeakerProfile.from(
            store: store,
            deviceBucket: deviceBucket,
            noiseFloorRMS: noiseFloorRMS
        )
        return evaluateLiveWindow(
            pcm24kMono: pcm24kMono,
            minDurationMs: minDurationMs,
            windowSeconds: windowSeconds,
            ownerProfile: snapshot
        )
    }

    /// Non-blocking background queue variant of `evaluateLiveWindow`.
    public func evaluateLiveWindowAsync(
        pcm24kMono: Data,
        minDurationMs: Double = 600.0,
        windowSeconds: Double = 1.5,
        ownerProfile: LiveOwnerSpeakerProfile
    ) async -> LiveSpeakerHint {
        await withCheckedContinuation { continuation in
            inferenceQueue.async { [self] in
                let hint = self.evaluateLiveWindow(
                    pcm24kMono: pcm24kMono,
                    minDurationMs: minDurationMs,
                    windowSeconds: windowSeconds,
                    ownerProfile: ownerProfile
                )
                continuation.resume(returning: hint)
            }
        }
    }

    private static func classifyLiveSpeakerHint(
        embedding: [Float],
        normalizedPrototypes: [[Float]],
        ownerMediumThreshold: Float,
        nonOwnerUpperBound: Float,
        allowNonOwnerClassification: Bool
    ) -> LiveSpeakerHint {
        var bestSimilarity: Float = -1.0
        for prototype in normalizedPrototypes {
            let sim = SpeakerEmbeddingMath.cosineSimilarity(embedding, prototype)
            if sim > bestSimilarity {
                bestSimilarity = sim
            }
        }

        if bestSimilarity >= ownerMediumThreshold {
            return .owner
        }

        guard allowNonOwnerClassification, bestSimilarity < nonOwnerUpperBound else {
            return .unknown
        }

        return .other
    }

    /// Computes overlapping window index ranges for a waveform of `totalSamples`.
    /// When the final regular-stride window does not cover the utterance tail (for instance, an
    /// exact 2.0 s = 32,000-sample utterance with 1.5 s window and 0.75 s stride), appends a
    /// tail-aligned full window `[totalSamples - windowSamples ..< totalSamples]` so speaker
    /// transitions near the end of `>= 2000 ms` utterances are never missed.
    internal static func computeSlidingWindowRanges(
        totalSamples: Int,
        windowSamples: Int,
        strideSamples: Int,
        minTailSamples: Int
    ) -> [Range<Int>] {
        guard totalSamples >= windowSamples, windowSamples > 0, strideSamples > 0 else {
            return []
        }

        var ranges: [Range<Int>] = []
        var start = 0
        while start + windowSamples <= totalSamples {
            ranges.append(start..<(start + windowSamples))
            start += strideSamples
        }

        if let lastEnd = ranges.last?.upperBound, lastEnd < totalSamples {
            let uncoveredTail = totalSamples - lastEnd
            if ranges.count == 1 || uncoveredTail >= minTailSamples {
                let tailStart = totalSamples - windowSamples
                if tailStart > (ranges.last?.lowerBound ?? -1) {
                    ranges.append(tailStart..<totalSamples)
                }
            }
        }
        return ranges
    }
}
