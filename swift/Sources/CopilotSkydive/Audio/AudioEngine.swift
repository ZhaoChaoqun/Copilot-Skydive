import AVFoundation
import Accelerate
import Foundation

/// Captures microphone audio via native `AVAudioEngine`, resamples to 24 kHz mono PCM16
/// in real time using `AVAudioConverter`, computes 60 Hz RMS/peak audio levels via Accelerate (vDSP)
/// for the Metal liquid orb shader, and emits 100 ms PCM chunks for the Realtime WebSocket.
public final class AudioCaptureEngine: @unchecked Sendable {
    public static let targetSampleRate: Double = 24000.0
    public static let chunkBytes: Int = 2400 * 2 // 100 ms @ 24 kHz PCM16 mono

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var isRunning = false
    private var isMuted = false
    private var pendingPCM = Data()
    private var lastMeterTime: CFAbsoluteTime = 0
    private var smoothedLevel: Float = 0

    public var onPCMChunk: ((Data) -> Void)?
    public var onAudioLevel: ((Float, Float) -> Void)?

    public init() {}

    public func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        if muted {
            pendingPCM.removeAll(keepingCapacity: true)
            smoothedLevel = 0
        }
        lock.unlock()
        if muted {
            onAudioLevel?(0, 0)
        }
    }

    public var running: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning
    }

    public func start() throws {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        isRunning = true
        pendingPCM.removeAll(keepingCapacity: true)
        lock.unlock()

        let inputNode = engine.inputNode
        var tapInstalled = false
        do {
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw NSError(domain: "CopilotSkydive.Audio", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "未检测到可用的麦克风输入设备"
                ])
            }

            guard let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: true
            ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw NSError(domain: "CopilotSkydive.Audio", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "无法初始化 24 kHz PCM16 音频转换器"
                ])
            }

            // Tap ~40 ms frames for ultra-responsive Metal orb voice reactivity
            let tapFrames = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.035)))
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
                self?.processInputBuffer(buffer, converter: converter, targetFormat: targetFormat)
            }
            tapInstalled = true

            engine.prepare()
            try engine.start()
        } catch {
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
            }
            engine.stop()
            lock.lock()
            isRunning = false
            pendingPCM.removeAll(keepingCapacity: false)
            lock.unlock()
            throw error
        }
    }

    public func stop() {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        pendingPCM.removeAll(keepingCapacity: false)
        lock.unlock()
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        onAudioLevel?(0, 0)
    }

    private func processInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        // Compute real-time RMS & peak directly on float channel data with vDSP
        let (rms, peak) = computeMeter(buffer)

        lock.lock()
        let muted = isMuted
        if muted {
            smoothedLevel = 0
        } else {
            let compressed = min(1.0, powf(rms * 5.6, 0.70))
            // Fast attack, graceful release
            let alpha: Float = compressed > smoothedLevel ? 0.58 : 0.24
            smoothedLevel = smoothedLevel + (compressed - smoothedLevel) * alpha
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

        // Resample to 24 kHz mono PCM16
        let ratio = Self.targetSampleRate / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

        var error: NSError?
        var provided = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }

        let status = converter.convert(to: outBuffer, error: &error, withInputFrom: inputBlock)
        guard status != .error, outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return
        }

        let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
        let frameData = Data(bytes: int16Ptr, count: byteCount)

        var readyChunks: [Data] = []
        lock.lock()
        pendingPCM.append(frameData)
        while pendingPCM.count >= Self.chunkBytes {
            readyChunks.append(pendingPCM.prefix(Self.chunkBytes))
            pendingPCM.removeFirst(Self.chunkBytes)
        }
        lock.unlock()

        for chunk in readyChunks {
            onPCMChunk?(chunk)
        }
    }

    private func computeMeter(_ buffer: AVAudioPCMBuffer) -> (Float, Float) {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return (0, 0) }
        if let ch = buffer.floatChannelData?[0] {
            var rms: Float = 0
            var peak: Float = 0
            vDSP_rmsqv(ch, 1, &rms, vDSP_Length(count))
            vDSP_maxmgv(ch, 1, &peak, vDSP_Length(count))
            return (rms, peak)
        }
        return (0, 0)
    }
}
