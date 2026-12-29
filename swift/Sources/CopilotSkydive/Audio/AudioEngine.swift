import AVFoundation
import Accelerate
import Foundation

/// Lightweight diagnostic snapshot of the capture-only microphone pipeline.
public struct AudioCaptureDiagnostics: Sendable, Equatable {
    public let isRunning: Bool
    public let isMuted: Bool
    public let configChangeRecoveryCount: Int

    public init(isRunning: Bool, isMuted: Bool, configChangeRecoveryCount: Int) {
        self.isRunning = isRunning
        self.isMuted = isMuted
        self.configChangeRecoveryCount = configChangeRecoveryCount
    }
}

/// Reusable capture conversion pipeline normalizing arbitrary CoreAudio input formats
/// (mono, stereo, or multi-channel Float32 interleaved/deinterleaved) into 24 kHz mono
/// Int16 PCM suitable for speech-to-text / Voice Live uplink.
public struct AudioCaptureConverter: @unchecked Sendable {
    public let inputFormat: AVAudioFormat
    public let converterInputFormat: AVAudioFormat
    public let targetFormat: AVAudioFormat
    public let converter: AVAudioConverter
    public let extractsChannel0MonoFloat32: Bool
    public let monoInputFormat: AVAudioFormat?
}

/// One-shot silence-output watchdog detecting silent PCM conversion regressions where
/// microphone input has active energy yet converted PCM16 output stays all-zero.
public struct AudioZeroPCMWatchdog: Sendable, Equatable {
    public static let defaultThresholdBuffers: Int = 20
    public static let defaultMinInputRMS: Float = 0.005

    public let thresholdBuffers: Int
    public let minInputRMS: Float
    public private(set) var consecutiveZeroPCMCount: Int = 0
    public private(set) var warningEmitted: Bool = false

    public init(
        thresholdBuffers: Int = AudioZeroPCMWatchdog.defaultThresholdBuffers,
        minInputRMS: Float = AudioZeroPCMWatchdog.defaultMinInputRMS
    ) {
        self.thresholdBuffers = max(1, thresholdBuffers)
        self.minInputRMS = minInputRMS
    }

    public mutating func reset() {
        consecutiveZeroPCMCount = 0
        warningEmitted = false
    }

    public mutating func resetConsecutiveCount() {
        consecutiveZeroPCMCount = 0
    }

    /// Returns `true` once per capture session when `thresholdBuffers` consecutive non-muted
    /// buffers have `inputRMS > minInputRMS` while `outputPCM16Peak == 0`.
    @discardableResult
    public mutating func observe(isMuted: Bool, inputRMS: Float, outputPCM16Peak: Int) -> Bool {
        if isMuted {
            consecutiveZeroPCMCount = 0
            return false
        }
        if inputRMS > minInputRMS && outputPCM16Peak == 0 {
            consecutiveZeroPCMCount += 1
            if !warningEmitted && consecutiveZeroPCMCount >= thresholdBuffers {
                warningEmitted = true
                return true
            }
            return false
        }
        consecutiveZeroPCMCount = 0
        return false
    }
}

/// Capture-only macOS CoreAudio microphone engine for silent text-HUD mode:
/// - Captures microphone audio without `VoiceProcessingIO` or any playback graph
///   (avoids the Apple Silicon 9-channel `AUVPAggregate` silent-PCM bug).
/// - Resamples mono or multi-channel input cleanly to 24 kHz mono PCM16 (40 ms chunks).
/// - Drives 60 Hz vDSP RMS/peak HUD metering, mute state, and `.AVAudioEngineConfigurationChange` recovery.
public final class AudioCaptureEngine: @unchecked Sendable {
    public static let targetSampleRate: Double = 24000.0
    public static let chunkBytes: Int = 960 * 2 // 40 ms @ 24 kHz PCM16 mono

    private let lock = NSLock()
    private static let engineQueueKey = DispatchSpecificKey<UInt8>()
    private let engineQueue: DispatchQueue

    private var captureEngine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var recoveryWorkItem: DispatchWorkItem?

    private var engineEpoch: UInt64 = 0
    private var isRunning = false
    private var isMuted = false
    private var configChangeRecoveryCount = 0

    // Opt-in QA fixture input driver (disabled with zero overhead in normal launches).
    private var externalFixtureMode = false
    private var onExternalCaptureStateChanged: ((Bool) -> Void)?

    private var pendingPCM = Data()
    private var lastMeterTime: CFAbsoluteTime = 0
    private var smoothedLevel: Float = 0

    public var onPCMChunk: ((Data) -> Void)?
    public var onAudioLevel: ((Float, Float) -> Void)?

    public init() {
        let queue = DispatchQueue(label: "copilot.skydive.audio.engine", qos: .userInitiated)
        queue.setSpecific(key: Self.engineQueueKey, value: 1)
        self.engineQueue = queue
    }

    deinit {
        stop()
    }

    // MARK: - State & Diagnostics

    public func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        if muted {
            pendingPCM = Data()
            smoothedLevel = 0
        }
        lock.unlock()
        if muted {
            onAudioLevel?(0, 0)
        }
    }

    public var muted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isMuted
    }

    public var running: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning
    }

    public var isExternalFixtureInputEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return externalFixtureMode
    }

    /// Attaches an opt-in QA audio fixture driver so `start()` / `stop()` drive the fixture feeder
    /// without opening a physical CoreAudio microphone tap. Strictly unused in normal launches.
    public func enableExternalFixtureInput(onStateChanged: @escaping (Bool) -> Void) {
        lock.lock()
        externalFixtureMode = true
        onExternalCaptureStateChanged = onStateChanged
        let alreadyRunning = isRunning
        lock.unlock()
        if alreadyRunning {
            onStateChanged(true)
        }
    }

    public func disableExternalFixtureInput() {
        lock.lock()
        let callback = onExternalCaptureStateChanged
        let wasRunning = isRunning && externalFixtureMode
        externalFixtureMode = false
        onExternalCaptureStateChanged = nil
        lock.unlock()
        if wasRunning {
            callback?(false)
        }
    }

    public func diagnostics() -> AudioCaptureDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return AudioCaptureDiagnostics(
            isRunning: isRunning,
            isMuted: isMuted,
            configChangeRecoveryCount: configChangeRecoveryCount
        )
    }

    // MARK: - Capture Lifecycle

    private func performOnEngineQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.engineQueueKey) != nil {
            return try body()
        }
        return try engineQueue.sync(execute: body)
    }

    public func start() throws {
        try performOnEngineQueue {
            try startCaptureLocked()
        }
    }

    public func stop() {
        performOnEngineQueue {
            teardownEngineLocked()
        }
        onAudioLevel?(0, 0)
    }

    private func startCaptureLocked() throws {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        engineEpoch &+= 1
        let epoch = engineEpoch
        if externalFixtureMode {
            pendingPCM = Data()
            isRunning = true
            let callback = onExternalCaptureStateChanged
            lock.unlock()
            callback?(true)
            return
        }
        lock.unlock()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        let captureConverter = try Self.makeCaptureConverter(from: inputFormat)

        lock.lock()
        pendingPCM = Data()
        lock.unlock()

        let tapFrames = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.020)))
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, captureConverter: captureConverter)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            throw error
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleConfigurationRecovery(forEpoch: epoch)
        }

        lock.lock()
        captureEngine = engine
        configObserver = observer
        isRunning = true
        lock.unlock()
    }

    private func scheduleConfigurationRecovery(forEpoch epoch: UInt64) {
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.recoveryWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let shouldRecover = self.isRunning && self.engineEpoch == epoch
                if shouldRecover {
                    self.configChangeRecoveryCount += 1
                }
                self.lock.unlock()
                guard shouldRecover else { return }

                self.teardownEngineLocked()
                try? self.startCaptureLocked()
            }
            self.recoveryWorkItem = work
            self.engineQueue.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
        }
    }

    private func teardownEngineLocked() {
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil

        lock.lock()
        engineEpoch &+= 1
        let observer = configObserver
        configObserver = nil
        let oldEngine = captureEngine
        captureEngine = nil
        let wasExternalRunning = externalFixtureMode && isRunning
        let externalCallback = onExternalCaptureStateChanged
        isRunning = false
        pendingPCM = Data()
        lock.unlock()

        if wasExternalRunning {
            externalCallback?(false)
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let oldEngine {
            oldEngine.inputNode.removeTap(onBus: 0)
            oldEngine.stop()
        }
    }

    // MARK: - Capture Metering & Resampling

    public static func makeTargetPCM16Format() -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        )
    }

    /// Builds a capture converter targeting 24 kHz mono PCM16.
    /// Multi-channel Float32 inputs are normalized via channel-0 mono extraction so CoreAudio
    /// never falls back to a silent mix matrix when channel layouts are unspecified.
    public static func makeCaptureConverter(from inputFormat: AVAudioFormat) throws -> AudioCaptureConverter {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "CopilotSkydive.Audio", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "未检测到可用的麦克风输入设备"
            ])
        }
        guard let targetFormat = makeTargetPCM16Format() else {
            throw NSError(domain: "CopilotSkydive.Audio", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "无法初始化 24 kHz PCM16 音频转换器"
            ])
        }

        let extractsChannel0MonoFloat32 = inputFormat.channelCount > 1
            && inputFormat.commonFormat == .pcmFormatFloat32
        let monoInputFormat: AVAudioFormat?
        let converterInputFormat: AVAudioFormat

        if extractsChannel0MonoFloat32 {
            guard let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw NSError(domain: "CopilotSkydive.Audio", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "无法初始化单声道 Float32 音频格式"
                ])
            }
            monoInputFormat = mono
            converterInputFormat = mono
        } else {
            monoInputFormat = nil
            converterInputFormat = inputFormat
        }

        guard let converter = AVAudioConverter(from: converterInputFormat, to: targetFormat) else {
            throw NSError(domain: "CopilotSkydive.Audio", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "无法初始化 24 kHz PCM16 音频转换器"
            ])
        }

        if !extractsChannel0MonoFloat32 && inputFormat.channelCount > 1 {
            converter.channelMap = [0]
        }

        return AudioCaptureConverter(
            inputFormat: inputFormat,
            converterInputFormat: converterInputFormat,
            targetFormat: targetFormat,
            converter: converter,
            extractsChannel0MonoFloat32: extractsChannel0MonoFloat32,
            monoInputFormat: monoInputFormat
        )
    }

    /// Extracts channel 0 from a Float32 PCM buffer (deinterleaved or interleaved) into a 1ch deinterleaved Float32 buffer.
    public static func extractChannel0MonoFloat32(
        from buffer: AVAudioPCMBuffer,
        monoFormat: AVAudioFormat? = nil
    ) -> AVAudioPCMBuffer? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let src = floatChannel0Pointer(of: buffer) else {
            return nil
        }

        guard let resolvedMonoFormat = monoFormat ?? AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: buffer.format.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let monoBuffer = AVAudioPCMBuffer(pcmFormat: resolvedMonoFormat, frameCapacity: buffer.frameLength),
        let dst = monoBuffer.floatChannelData?[0] else {
            return nil
        }
        monoBuffer.frameLength = buffer.frameLength

        let channelCount = Int(buffer.format.channelCount)
        if buffer.format.isInterleaved && channelCount > 1 {
            for i in 0..<frameCount {
                dst[i] = src[i * channelCount]
            }
        } else {
            memcpy(dst, src, frameCount * MemoryLayout<Float>.size)
        }
        return monoBuffer
    }

    /// Converts a captured `AVAudioPCMBuffer` into 24 kHz mono Int16 PCM `Data`.
    public static func convertCaptureBufferToPCM16(
        _ buffer: AVAudioPCMBuffer,
        using captureConverter: AudioCaptureConverter
    ) -> Data? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }

        let sourceBuffer: AVAudioPCMBuffer
        if captureConverter.extractsChannel0MonoFloat32,
           buffer.format.channelCount > 1,
           buffer.format.commonFormat == .pcmFormatFloat32 {
            guard let mono = extractChannel0MonoFloat32(
                from: buffer,
                monoFormat: captureConverter.monoInputFormat
            ) else {
                return nil
            }
            sourceBuffer = mono
        } else {
            sourceBuffer = buffer
        }

        let ratio = captureConverter.targetFormat.sampleRate / sourceBuffer.format.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(
            pcmFormat: captureConverter.targetFormat,
            frameCapacity: outCap
        ) else {
            return nil
        }

        var error: NSError?
        var provided = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        let status = captureConverter.converter.convert(
            to: outBuffer,
            error: &error,
            withInputFrom: inputBlock
        )
        guard status != .error,
              outBuffer.frameLength > 0,
              let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return nil
        }

        let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
        return Data(bytes: int16Ptr, count: byteCount)
    }

    /// Computes peak absolute Int16 sample amplitude across little-endian PCM16 bytes.
    public static func maxAbsPCM16(_ pcm16Data: Data) -> Int {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        return pcm16Data.withUnsafeBytes { raw in
            var peak = 0
            for i in 0..<sampleCount {
                let sample = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                let mag = Int(abs(Int32(sample)))
                if mag > peak {
                    peak = mag
                }
            }
            return peak
        }
    }

    private static func floatChannel0Pointer(of buffer: AVAudioPCMBuffer) -> UnsafePointer<Float>? {
        if let ptr = buffer.floatChannelData?[0] {
            return UnsafePointer(ptr)
        }
        guard buffer.format.commonFormat == .pcmFormatFloat32 else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard let first = abl.first, let mData = first.mData else { return nil }
        return UnsafePointer(mData.assumingMemoryBound(to: Float.self))
    }

    /// Linear RMS floor aligned with `ClientEnergyVAD.Configuration.defaultSileroRMSPreGateThreshold` (`0.004`).
    /// Mic room silence (`-66 dBFS .. -48 dBFS`) gates cleanly to `0.0` instead of being expanded by `powf(..., 0.70)`.
    public static let visualLevelLinearRMSFloor: Float = Float(ClientEnergyVAD.Configuration.defaultSileroRMSPreGateThreshold)

    /// Maps linear microphone RMS in `[0, 1]` to a compressed visual level in `[0, 1]`,
    /// returning `0.0` for room noise below `linearRMSFloor` (`0.004`).
    public static func visualLevel(
        fromLinearRMS rms: Float,
        linearRMSFloor: Float = AudioCaptureEngine.visualLevelLinearRMSFloor
    ) -> Float {
        guard rms.isFinite, rms >= linearRMSFloor, rms > 0.0 else {
            return 0.0
        }
        return min(1.0, powf(rms * 5.6, 0.70))
    }

    internal func processInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        captureConverter: AudioCaptureConverter
    ) {
        let (rms, peak) = Self.computeMeter(buffer)
        emitMeterAndPCM16(rms: rms, peak: peak) {
            Self.convertCaptureBufferToPCM16(buffer, using: captureConverter)
        }
    }

    /// Feeds 24 kHz mono PCM16 bytes through the exact metering, mute-gating, 40ms chunking,
    /// and callback (`onAudioLevel` + `onPCMChunk`) pipeline used by live microphone capture.
    /// Returns `true` when the engine was running and accepted the frame; `false` if dropped because stopped.
    @discardableResult
    public func ingestExternalPCM16Chunk(_ pcm16Data: Data) -> Bool {
        guard !pcm16Data.isEmpty else { return false }
        let active: Bool = lock.withLock { isRunning }
        guard active else { return false }
        let (rms, peak) = Self.computeMeterPCM16(pcm16Data)
        emitMeterAndPCM16(rms: rms, peak: peak) { pcm16Data }
        return true
    }

    private func emitMeterAndPCM16(
        rms: Float,
        peak: Float,
        pcm16Provider: () -> Data?
    ) {
        lock.lock()
        let muted = isMuted
        if muted {
            smoothedLevel = 0
        } else {
            let compressed = Self.visualLevel(fromLinearRMS: rms)
            let alpha: Float = compressed > smoothedLevel ? 0.58 : 0.24
            var nextLevel = smoothedLevel + (compressed - smoothedLevel) * alpha
            if compressed == 0.0 && nextLevel < AudioMeterModel.silenceDeadbandThreshold {
                nextLevel = 0.0
            }
            smoothedLevel = nextLevel
        }
        let levelOut = smoothedLevel
        let peakOut = muted ? 0 : min(1.0, peak * 1.4)
        let now = CFAbsoluteTimeGetCurrent()
        let shouldEmitMeter = (now - lastMeterTime) >= 0.016 // up to ~60 Hz
        if shouldEmitMeter {
            lastMeterTime = now
        }
        lock.unlock()

        if shouldEmitMeter {
            onAudioLevel?(levelOut, peakOut)
        }

        if muted { return }

        guard let frameData = pcm16Provider(), !frameData.isEmpty else { return }

        var readyChunks: [Data] = []
        lock.lock()
        pendingPCM.append(frameData)
        let totalCount = pendingPCM.count
        if totalCount >= Self.chunkBytes {
            var offset = pendingPCM.startIndex
            let endIndex = pendingPCM.endIndex
            readyChunks.reserveCapacity(totalCount / Self.chunkBytes)
            while (endIndex - offset) >= Self.chunkBytes {
                let nextOffset = offset + Self.chunkBytes
                readyChunks.append(pendingPCM.subdata(in: offset..<nextOffset))
                offset = nextOffset
            }
            if offset == endIndex {
                pendingPCM = Data()
            } else {
                pendingPCM = pendingPCM.subdata(in: offset..<endIndex)
            }
        }
        lock.unlock()

        for chunk in readyChunks {
            onPCMChunk?(chunk)
        }
    }

    public static func computeMeterPCM16(_ pcm16Data: Data) -> (rms: Float, peak: Float) {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return (0, 0) }
        var sumSq: Double = 0
        var maxAbs: Float = 0
        let scale: Float = 1.0 / 32768.0
        pcm16Data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let s = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                let v = Float(s) * scale
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
                sumSq += Double(v * v)
            }
        }
        return (Float(sqrt(sumSq / Double(sampleCount))), maxAbs)
    }

    public static func computeMeter(_ buffer: AVAudioPCMBuffer) -> (rms: Float, peak: Float) {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return (0, 0) }
        let stride = buffer.format.isInterleaved
            ? vDSP_Stride(max(1, Int(buffer.format.channelCount)))
            : 1
        if let ch = floatChannel0Pointer(of: buffer) {
            var rms: Float = 0
            var peak: Float = 0
            vDSP_rmsqv(ch, stride, &rms, vDSP_Length(count))
            vDSP_maxmgv(ch, stride, &peak, vDSP_Length(count))
            return (rms, peak)
        }
        if let int16Ch = buffer.int16ChannelData?[0] {
            let step = Int(stride)
            var sumSq: Double = 0
            var maxAbs: Float = 0
            let scale: Float = 1.0 / 32768.0
            for i in 0..<count {
                let v = Float(int16Ch[i * step]) * scale
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
                sumSq += Double(v * v)
            }
            return (Float(sqrt(sumSq / Double(count))), maxAbs)
        }
        return (0, 0)
    }
}
