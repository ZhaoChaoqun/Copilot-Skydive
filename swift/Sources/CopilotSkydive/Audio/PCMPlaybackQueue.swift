import AVFoundation
import Accelerate
import Foundation

/// Abstraction over `AVAudioPlayerNode` scheduling so `PCMPlaybackQueue` can drive
/// live CoreAudio playback and also be unit-tested deterministically without audio hardware.
public protocol AudioBufferScheduling: AnyObject, Sendable {
    var isEngineRunning: Bool { get }
    var isPlaying: Bool { get }
    func play()
    func stop()
    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void)
}

/// Live `AVAudioPlayerNode` adapter for `PCMPlaybackQueue`.
public final class AVAudioPlayerNodeAdapter: AudioBufferScheduling, @unchecked Sendable {
    public let node: AVAudioPlayerNode

    public init(node: AVAudioPlayerNode) {
        self.node = node
    }

    public var isEngineRunning: Bool {
        node.engine?.isRunning ?? false
    }

    public var isPlaying: Bool {
        node.isPlaying
    }

    public func play() {
        guard let engine = node.engine, engine.isRunning else { return }
        if !node.isPlaying {
            node.play()
        }
    }

    public func stop() {
        if node.isPlaying {
            node.stop()
        } else if node.engine != nil {
            // Even if paused/idle, stop() clears any previously scheduled buffers inside AVAudioPlayerNode.
            node.stop()
        }
    }

    public func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        guard node.engine != nil else {
            completion()
            return
        }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            completion()
        }
    }
}

/// Immutable diagnostic snapshot of `PCMPlaybackQueue` state.
public struct PCMPlaybackSnapshot: Sendable, Equatable {
    public let pendingChunkCount: Int
    public let inFlightChunkCount: Int
    public let totalQueuedChunkCount: Int
    public let pendingByteCount: Int
    public let totalEnqueuedChunks: Int
    public let totalCompletedChunks: Int
    public let flushCount: Int
    public let flushGeneration: UInt64

    public init(
        pendingChunkCount: Int,
        inFlightChunkCount: Int,
        pendingByteCount: Int,
        totalEnqueuedChunks: Int,
        totalCompletedChunks: Int,
        flushCount: Int,
        flushGeneration: UInt64
    ) {
        self.pendingChunkCount = pendingChunkCount
        self.inFlightChunkCount = inFlightChunkCount
        self.totalQueuedChunkCount = pendingChunkCount + inFlightChunkCount
        self.pendingByteCount = pendingByteCount
        self.totalEnqueuedChunks = totalEnqueuedChunks
        self.totalCompletedChunks = totalCompletedChunks
        self.flushCount = flushCount
        self.flushGeneration = flushGeneration
    }
}

/// Thread-safe, deterministically unit-testable 24 kHz mono PCM16 playback queue.
///
/// Tracks pending and in-flight PCM chunks, converts signed 16-bit interleaved PCM
/// into normalized Float32 `AVAudioPCMBuffer` instances via Accelerate (vDSP),
/// and provides zero-tail instant Barge-In interruption via `flush()`.
public final class PCMPlaybackQueue: @unchecked Sendable {
    public static let defaultSampleRate: Double = 24000.0
    public static let defaultChannels: AVAudioChannelCount = 1

    public let sampleRate: Double
    public let playbackFormat: AVAudioFormat
    public let maxInFlightChunks: Int
    public let maxPendingChunks: Int

    private let lock = NSLock()
    private var pendingChunks: [Data] = []
    private var pendingBytes: Int = 0
    private var inFlightCount: Int = 0
    private var totalEnqueued: Int = 0
    private var totalCompleted: Int = 0
    private var flushCounter: Int = 0
    private var generation: UInt64 = 1
    private weak var scheduler: AudioBufferScheduling?
    private var retainedScheduler: AudioBufferScheduling?

    public init(
        sampleRate: Double = defaultSampleRate,
        maxInFlightChunks: Int = 8,
        maxPendingChunks: Int = 512,
        scheduler: AudioBufferScheduling? = nil
    ) {
        self.sampleRate = sampleRate
        self.playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: Self.defaultChannels,
            interleaved: false
        )!
        self.maxInFlightChunks = max(1, maxInFlightChunks)
        self.maxPendingChunks = max(1, maxPendingChunks)
        self.scheduler = scheduler
        self.retainedScheduler = scheduler
    }

    /// Attaches or detaches the active `AudioBufferScheduling` backend and pumps any queued chunks.
    public func attach(scheduler newScheduler: AudioBufferScheduling?) {
        lock.lock()
        self.scheduler = newScheduler
        self.retainedScheduler = newScheduler
        if newScheduler == nil {
            self.inFlightCount = 0
            self.generation &+= 1
        }
        lock.unlock()

        if newScheduler != nil {
            drainToScheduler()
        }
    }

    /// Enqueues a 24 kHz mono little-endian PCM16 chunk for playback.
    public func enqueue(_ pcm16Data: Data) {
        let usableBytes = (pcm16Data.count / MemoryLayout<Int16>.size) * MemoryLayout<Int16>.size
        guard usableBytes > 0 else { return }
        let normalized = usableBytes == pcm16Data.count ? pcm16Data : pcm16Data.prefix(usableBytes)

        var hasScheduler = false
        lock.lock()
        while pendingChunks.count >= maxPendingChunks {
            let dropped = pendingChunks.removeFirst()
            pendingBytes -= dropped.count
        }
        pendingChunks.append(normalized)
        pendingBytes += normalized.count
        totalEnqueued += 1
        hasScheduler = (scheduler != nil)
        lock.unlock()

        if hasScheduler {
            drainToScheduler()
        }
    }

    /// Pops the next queued PCM16 chunk and converts it into a Float32 `AVAudioPCMBuffer`,
    /// incrementing the in-flight chunk counter under the current flush generation.
    public func dequeueNextBuffer() -> (buffer: AVAudioPCMBuffer, generation: UInt64)? {
        lock.lock()
        guard !pendingChunks.isEmpty else {
            lock.unlock()
            return nil
        }
        let chunk = pendingChunks.removeFirst()
        pendingBytes -= chunk.count
        let gen = generation
        guard let buffer = Self.makeFloat32Buffer(fromPCM16: chunk, sampleRate: sampleRate) else {
            lock.unlock()
            return nil
        }
        inFlightCount += 1
        lock.unlock()
        return (buffer, gen)
    }

    /// Marks an in-flight buffer completed. Stale completions from prior flush generations are ignored.
    public func markBufferCompleted(generation completedGeneration: UInt64) {
        var shouldDrain = false
        lock.lock()
        if completedGeneration == generation {
            if inFlightCount > 0 {
                inFlightCount -= 1
            }
            totalCompleted += 1
            shouldDrain = (scheduler != nil && !pendingChunks.isEmpty)
        }
        lock.unlock()

        if shouldDrain {
            drainToScheduler()
        }
    }

    /// Immediately clears all pending chunks, invalidates in-flight completion tokens,
    /// and stops the player node for zero-tail instant Barge-In interruption.
    public func flush() {
        lock.lock()
        pendingChunks.removeAll(keepingCapacity: true)
        pendingBytes = 0
        inFlightCount = 0
        generation &+= 1
        flushCounter += 1
        let activeScheduler = scheduler
        lock.unlock()

        if let activeScheduler {
            activeScheduler.stop()
            if activeScheduler.isEngineRunning {
                activeScheduler.play()
            }
        }
    }

    public func snapshot() -> PCMPlaybackSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return PCMPlaybackSnapshot(
            pendingChunkCount: pendingChunks.count,
            inFlightChunkCount: inFlightCount,
            pendingByteCount: pendingBytes,
            totalEnqueuedChunks: totalEnqueued,
            totalCompletedChunks: totalCompleted,
            flushCount: flushCounter,
            flushGeneration: generation
        )
    }

    public var pendingChunkCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingChunks.count
    }

    public var inFlightChunkCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightCount
    }

    public var totalQueuedChunkCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingChunks.count + inFlightCount
    }

    public var pendingByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingBytes
    }

    public var flushCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return flushCounter
    }

    public var flushGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    // MARK: - Format Conversion & Silence Detection

    /// Converts mono little-endian signed 16-bit PCM `Data` into a non-interleaved Float32 `AVAudioPCMBuffer`.
    public static func makeFloat32Buffer(
        fromPCM16 data: Data,
        sampleRate: Double = defaultSampleRate
    ) -> AVAudioPCMBuffer? {
        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0 else { return nil }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: defaultChannels,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ), let floatChannel = buffer.floatChannelData?[0] else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let int16Ptr = baseAddress.assumingMemoryBound(to: Int16.self)
            var scale: Float = 1.0 / 32768.0
            vDSP_vflt16(int16Ptr, 1, floatChannel, 1, vDSP_Length(frameCount))
            vDSP_vsmul(floatChannel, 1, &scale, floatChannel, 1, vDSP_Length(frameCount))
        }
        return buffer
    }

    /// Returns `true` when every 16-bit PCM sample in `data` has absolute value <= `amplitudeThreshold`.
    public static func isSilencePCM16(_ data: Data, amplitudeThreshold: Int16 = 0) -> Bool {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return true }
        let limit = Int(max(0, amplitudeThreshold))
        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return true }
            let samples = baseAddress.assumingMemoryBound(to: Int16.self)
            for i in 0..<sampleCount {
                let sample = Int(samples[i])
                if abs(sample) > limit {
                    return false
                }
            }
            return true
        }
    }

    // MARK: - Scheduler Pumping

    private func drainToScheduler() {
        while true {
            var nextWork: (scheduler: AudioBufferScheduling, buffer: AVAudioPCMBuffer, generation: UInt64)?

            lock.lock()
            if let activeScheduler = scheduler,
               inFlightCount < maxInFlightChunks,
               !pendingChunks.isEmpty {
                let chunk = pendingChunks.removeFirst()
                pendingBytes -= chunk.count
                let gen = generation
                if let buffer = Self.makeFloat32Buffer(fromPCM16: chunk, sampleRate: sampleRate) {
                    inFlightCount += 1
                    nextWork = (activeScheduler, buffer, gen)
                }
            }
            lock.unlock()

            guard let work = nextWork else { break }

            if work.scheduler.isEngineRunning && !work.scheduler.isPlaying {
                work.scheduler.play()
            }
            let scheduledGen = work.generation
            work.scheduler.scheduleBuffer(work.buffer) { [weak self] in
                self?.markBufferCompleted(generation: scheduledGen)
            }
        }
    }
}
