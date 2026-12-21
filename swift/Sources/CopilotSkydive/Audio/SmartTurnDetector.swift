import CoreML
import Foundation

// MARK: - Protocol & Telemetry Result

/// Result of a single acoustic end-of-turn prediction, including inference timing for telemetry.
public struct AcousticTurnPrediction: Sendable, Equatable {
    /// End-of-turn completion probability in `[0, 1]`.
    public let probability: Double

    /// Wall-clock duration (ms) spent preparing the model input and executing inference.
    public let inferenceMs: Double

    public init(probability: Double, inferenceMs: Double) {
        self.probability = probability
        self.inferenceMs = inferenceMs
    }
}

/// Pure-Swift abstraction for local acoustic end-of-turn predictors (e.g. Smart-Turn v3.2 CoreML).
/// Allows unit tests to inject deterministic mocks without loading CoreML or touching disk.
public protocol AcousticTurnPredictor: Sendable {
    /// Predicts the probability in `[0, 1]` that the speaker has completed their turn
    /// given up to 8 seconds of 24 kHz mono PCM16 audio (`pcm24kMono`).
    /// Returns `nil` when inference is unavailable or fails.
    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double?

    /// Predicts end-of-turn probability along with measured inference latency in milliseconds.
    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction?
}

public extension AcousticTurnPredictor {
    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let probability = predictEndOfTurn(pcm24kMono: pcm24kMono) else {
            return nil
        }
        let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        return AcousticTurnPrediction(probability: probability, inferenceMs: elapsedMs)
    }
}

// MARK: - TurnAudioRingBuffer

/// Fixed-capacity ring buffer retaining up to 8 seconds of 24 kHz mono `Int16` PCM audio
/// (`192_000` samples = 384 KB) for the active turn, with O(1) amortized append and O(1) reset.
public struct TurnAudioRingBuffer: Sendable {
    public static let defaultCapacity = SmartTurnAudioResampler.maxInputSamples24k

    public let capacity: Int
    private var storage: [Int16]
    private var writeIndex: Int = 0
    private var count: Int = 0

    public var sampleCount: Int { count }
    public var isEmpty: Bool { count == 0 }

    public init(capacity: Int = TurnAudioRingBuffer.defaultCapacity) {
        let resolvedCapacity = max(1, capacity)
        self.capacity = resolvedCapacity
        self.storage = []
    }

    /// Appends little-endian mono PCM16 bytes into the ring buffer in O(chunk sample count),
    /// safely handling arbitrary byte alignment.
    public mutating func append(pcm16Data: Data) {
        let incomingCount = pcm16Data.count / 2
        guard incomingCount > 0 else { return }
        ensureStorageAllocated()

        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }

            if incomingCount >= capacity {
                let dropSamples = incomingCount - capacity
                let srcOffsetBytes = dropSamples * 2
                copyLittleEndianSamples(
                    from: base.advanced(by: srcOffsetBytes),
                    sampleCount: capacity,
                    intoStorageAt: 0
                )
                writeIndex = 0
                count = capacity
                return
            }

            let firstSpan = min(incomingCount, capacity - writeIndex)
            copyLittleEndianSamples(
                from: base,
                sampleCount: firstSpan,
                intoStorageAt: writeIndex
            )

            let remainder = incomingCount - firstSpan
            if remainder > 0 {
                copyLittleEndianSamples(
                    from: base.advanced(by: firstSpan * 2),
                    sampleCount: remainder,
                    intoStorageAt: 0
                )
            }

            writeIndex = (writeIndex + incomingCount) % capacity
            count = min(capacity, count + incomingCount)
        }
    }

    /// Appends `Int16` PCM samples into the ring buffer in O(sample count).
    public mutating func append(samples: [Int16]) {
        guard !samples.isEmpty else { return }
        ensureStorageAllocated()

        let incomingCount = samples.count
        if incomingCount >= capacity {
            let start = incomingCount - capacity
            storage.withUnsafeMutableBufferPointer { dst in
                samples.withUnsafeBufferPointer { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                    dstBase.update(from: srcBase.advanced(by: start), count: capacity)
                }
            }
            writeIndex = 0
            count = capacity
            return
        }

        let firstSpan = min(incomingCount, capacity - writeIndex)
        storage.withUnsafeMutableBufferPointer { dst in
            samples.withUnsafeBufferPointer { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.advanced(by: writeIndex).update(from: srcBase, count: firstSpan)
                let remainder = incomingCount - firstSpan
                if remainder > 0 {
                    dstBase.update(from: srcBase.advanced(by: firstSpan), count: remainder)
                }
            }
        }

        writeIndex = (writeIndex + incomingCount) % capacity
        count = min(capacity, count + incomingCount)
    }

    /// Returns all currently buffered samples ordered from oldest to newest (at most `capacity`).
    public func snapshot() -> [Int16] {
        guard count > 0, storage.count == capacity else { return [] }
        if count < capacity {
            return Array(storage[0..<count])
        }

        var result = [Int16](repeating: 0, count: capacity)
        let tailCount = capacity - writeIndex
        result.withUnsafeMutableBufferPointer { dst in
            storage.withUnsafeBufferPointer { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: writeIndex), count: tailCount)
                if writeIndex > 0 {
                    dstBase.advanced(by: tailCount).update(from: srcBase, count: writeIndex)
                }
            }
        }
        return result
    }

    /// Resets the ring buffer in O(1) without releasing backing storage.
    public mutating func reset() {
        writeIndex = 0
        count = 0
    }

    private mutating func ensureStorageAllocated() {
        if storage.count != capacity {
            storage = [Int16](repeating: 0, count: capacity)
        }
    }

    private mutating func copyLittleEndianSamples(
        from srcRaw: UnsafeRawPointer,
        sampleCount: Int,
        intoStorageAt dstOffset: Int
    ) {
        guard sampleCount > 0 else { return }
        storage.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            #if _endian(little)
            memcpy(dstBase.advanced(by: dstOffset), srcRaw, sampleCount * MemoryLayout<Int16>.stride)
            #else
            let bytes = srcRaw.assumingMemoryBound(to: UInt8.self)
            for i in 0..<sampleCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                dstBase[dstOffset + i] = Int16(bitPattern: lo | hi)
            }
            #endif
        }
    }
}

// MARK: - SmartTurnAudioResampler

/// Resamples 24 kHz mono `Int16` PCM audio to 16 kHz normalized `Float32` (`[-1.0, 1.0]`)
/// via exact 3:2 linear interpolation and builds Smart-Turn's right-aligned 8-second window (`[1, 128000]`).
public enum SmartTurnAudioResampler {
    public static let inputSampleRate = 24_000
    public static let outputSampleRate = 16_000
    public static let windowSeconds = 8
    public static let windowSamples16k = outputSampleRate * windowSeconds // 128_000
    public static let maxInputSamples24k = inputSampleRate * windowSeconds // 192_000

    private static let pcm16Scale: Float = 1.0 / 32768.0

    /// Converts 24 kHz mono `Int16` PCM samples to 16 kHz normalized `Float32` in `[-1.0, 1.0]`.
    /// Every 3 input samples at 24 kHz produce 2 output samples at 16 kHz:
    /// `y[2k] = x[3k]`, `y[2k+1] = 0.5 * (x[3k+1] + x[3k+2])`.
    public static func resample24kTo16kFloat(_ pcm24kMono: [Int16]) -> [Float] {
        let outCount = (pcm24kMono.count * 2) / 3
        guard outCount > 0 else { return [] }

        var output = [Float](repeating: 0, count: outCount)
        pcm24kMono.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                resample24kSlice(srcBase, inputCount: src.count, into: dstBase, outputCount: outCount)
            }
        }
        return output
    }

    /// Produces a right-aligned `[windowLength]` `Float32` array from 24 kHz mono `Int16` PCM:
    /// zeros padded at the front, most recent audio at the end; audio longer than 8 seconds is
    /// truncated to the trailing 8 seconds.
    public static func makeRightAlignedWindow(
        pcm24kMono: [Int16],
        windowLength: Int = windowSamples16k
    ) -> [Float] {
        let resolvedLength = max(1, windowLength)
        var window = [Float](repeating: 0, count: resolvedLength)
        window.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            fillRightAlignedWindow(pcm24kMono: pcm24kMono, into: dstBase, windowLength: resolvedLength)
        }
        return window
    }

    /// Fills a contiguous `Float32` buffer of `windowLength` samples directly with right-aligned
    /// 16 kHz normalized audio (zeros at the front, most recent audio at the end) with zero
    /// intermediate heap allocations.
    public static func fillRightAlignedWindow(
        pcm24kMono: [Int16],
        into destination: UnsafeMutablePointer<Float>,
        windowLength: Int = windowSamples16k
    ) {
        guard windowLength > 0 else { return }

        let maxInputNeeded = (windowLength * 3 + 1) / 2
        let tailInputCount = min(pcm24kMono.count, maxInputNeeded)
        let resampledCount = min(windowLength, (tailInputCount * 2) / 3)

        guard resampledCount > 0 else {
            memset(destination, 0, windowLength * MemoryLayout<Float>.stride)
            return
        }

        let padCount = windowLength - resampledCount
        if padCount > 0 {
            memset(destination, 0, padCount * MemoryLayout<Float>.stride)
        }

        let startIndex = pcm24kMono.count - tailInputCount
        pcm24kMono.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            resample24kSlice(
                srcBase.advanced(by: startIndex),
                inputCount: tailInputCount,
                into: destination.advanced(by: padCount),
                outputCount: resampledCount
            )
        }
    }

    private static func resample24kSlice(
        _ src: UnsafePointer<Int16>,
        inputCount: Int,
        into dst: UnsafeMutablePointer<Float>,
        outputCount: Int
    ) {
        let scale = pcm16Scale
        let halfScale = scale * 0.5
        let pairCount = outputCount / 2

        var srcIdx = 0
        var dstIdx = 0
        for _ in 0..<pairCount {
            dst[dstIdx] = Float(src[srcIdx]) * scale
            dst[dstIdx + 1] = Float(Int32(src[srcIdx + 1]) + Int32(src[srcIdx + 2])) * halfScale
            srcIdx += 3
            dstIdx += 2
        }

        if (outputCount & 1) == 1, srcIdx < inputCount {
            dst[dstIdx] = Float(src[srcIdx]) * scale
        }
    }
}

// MARK: - SmartTurnCoreMLPredictor

/// Thread-safe native CoreML predictor for Smart-Turn v3.2 (`aufklarer/Smart-Turn-v3.2-CoreML`).
/// Runs on CPU + Apple Neural Engine with direct `MLMultiArray` `dataPointer` writes (< 0.2 ms prep).
public final class SmartTurnCoreMLPredictor: AcousticTurnPredictor, @unchecked Sendable {
    public static let inputFeatureName = "audio"
    public static let outputFeatureName = "probability"
    public static let defaultModelRelativePath = ".copilot-skydive/models/smart_turn.mlmodelc"

    public let modelURL: URL

    private let model: MLModel
    private let inputArray: MLMultiArray
    private let inputIsContiguous: Bool
    private let lock = NSLock()

    public init(
        modelURL: URL,
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine
    ) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        self.model = try MLModel(contentsOf: modelURL, configuration: config)
        self.modelURL = modelURL

        let array = try MLMultiArray(
            shape: [1, NSNumber(value: SmartTurnAudioResampler.windowSamples16k)],
            dataType: .float32
        )
        self.inputArray = array
        self.inputIsContiguous = (array.strides.last?.intValue ?? 0) == 1
    }

    /// Resolves `smart_turn.mlmodelc` in priority order:
    /// 1. `SKYDIVE_SMART_TURN_MODEL_PATH` env var
    /// 2. `Bundle.main.url(forResource: "smart_turn", withExtension: "mlmodelc")`
    /// 3. `~/.copilot-skydive/models/smart_turn.mlmodelc`
    ///
    /// Returns `nil` cleanly when disabled (`SKYDIVE_SMART_TURN=0` / `false`) or no valid bundle exists.
    public static func resolveDefaultModelURL(
        config: EnvConfig = .shared,
        bundle: Bundle = .main,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        if isExplicitlyDisabled(config: config) {
            return nil
        }

        if let rawEnvPath = config["SKYDIVE_SMART_TURN_MODEL_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEnvPath.isEmpty {
            let expanded = NSString(string: rawEnvPath).expandingTildeInPath
            let envURL = URL(fileURLWithPath: expanded, isDirectory: true)
            if isValidCompiledModelDirectory(envURL) {
                return envURL
            }
        }

        if let bundleURL = bundle.url(forResource: "smart_turn", withExtension: "mlmodelc"),
           isValidCompiledModelDirectory(bundleURL) {
            return bundleURL
        }

        let cacheURL = homeDirectory.appendingPathComponent(defaultModelRelativePath, isDirectory: true)
        if isValidCompiledModelDirectory(cacheURL) {
            return cacheURL
        }

        return nil
    }

    /// Loads the default Smart-Turn v3.2 CoreML predictor when enabled and available on disk.
    /// Returns `nil` silently (zero crash, zero warning) when disabled or model files are absent.
    public static func loadDefaultIfAvailable(
        config: EnvConfig = .shared,
        bundle: Bundle = .main,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> SmartTurnCoreMLPredictor? {
        guard let url = resolveDefaultModelURL(
            config: config,
            bundle: bundle,
            homeDirectory: homeDirectory
        ) else {
            return nil
        }
        return try? SmartTurnCoreMLPredictor(modelURL: url)
    }

    /// Runs a single silent inference to pre-warm CoreML / Apple Neural Engine execution plans.
    @discardableResult
    public func warmUp() -> Double? {
        predictEndOfTurn(pcm24kMono: [])
    }

    public func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        predictEndOfTurnWithTiming(pcm24kMono: pcm24kMono)?.probability
    }

    public func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        lock.lock()
        defer { lock.unlock() }

        let start = CFAbsoluteTimeGetCurrent()
        let windowLen = SmartTurnAudioResampler.windowSamples16k

        if inputIsContiguous {
            let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
            SmartTurnAudioResampler.fillRightAlignedWindow(
                pcm24kMono: pcm24kMono,
                into: ptr,
                windowLength: windowLen
            )
        } else {
            let window = SmartTurnAudioResampler.makeRightAlignedWindow(
                pcm24kMono: pcm24kMono,
                windowLength: windowLen
            )
            let stride = inputArray.strides.last?.intValue ?? 1
            let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<windowLen {
                ptr[i * stride] = window[i]
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            Self.inputFeatureName: MLFeatureValue(multiArray: inputArray)
        ]),
        let output = try? model.prediction(from: provider),
        let featureValue = output.featureValue(for: Self.outputFeatureName) else {
            return nil
        }

        let rawProb: Double
        if let multiArray = featureValue.multiArrayValue, multiArray.count > 0 {
            switch multiArray.dataType {
            case .float32:
                rawProb = Double(multiArray.dataPointer.assumingMemoryBound(to: Float.self)[0])
            case .double:
                rawProb = multiArray.dataPointer.assumingMemoryBound(to: Double.self)[0]
            default:
                rawProb = multiArray[0].doubleValue
            }
        } else {
            rawProb = featureValue.doubleValue
        }

        guard rawProb.isFinite else { return nil }
        let clamped = min(1.0, max(0.0, rawProb))
        let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        return AcousticTurnPrediction(probability: clamped, inferenceMs: elapsedMs)
    }

    private static func isExplicitlyDisabled(config: EnvConfig) -> Bool {
        guard let raw = config["SKYDIVE_SMART_TURN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty else {
            return false
        }
        return raw == "0" || raw == "false" || raw == "no" || raw == "off"
    }

    private static func isValidCompiledModelDirectory(_ url: URL) -> Bool {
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
