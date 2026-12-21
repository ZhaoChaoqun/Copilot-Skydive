import AVFoundation
import CoreAudio
import Foundation
import Security
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles

private final class MockAudioBufferScheduler: AudioBufferScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var _isEngineRunning: Bool
    private var _isPlaying: Bool = false
    private var scheduledBuffers: [(buffer: AVAudioPCMBuffer, completion: @Sendable () -> Void)] = []
    private var _playCount: Int = 0
    private var _stopCount: Int = 0

    init(engineRunning: Bool = true) {
        self._isEngineRunning = engineRunning
    }

    var isEngineRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isEngineRunning
    }

    var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPlaying
    }

    var playCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _playCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    var scheduledCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduledBuffers.count
    }

    func play() {
        lock.lock()
        _isPlaying = true
        _playCount += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        _isPlaying = false
        _stopCount += 1
        lock.unlock()
    }

    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        lock.lock()
        scheduledBuffers.append((buffer, completion))
        lock.unlock()
    }

    /// Fires the earliest uncompleted buffer callback to simulate CoreAudio completing playback.
    func completeFirstScheduledBuffer() {
        lock.lock()
        guard !scheduledBuffers.isEmpty else {
            lock.unlock()
            return
        }
        let item = scheduledBuffers.removeFirst()
        lock.unlock()
        item.completion()
    }
}

private final class ThreadSafeArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

private actor NoOpRealtimeTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConn = true

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.handler = handler
    }

    func connect() async throws { isConn = true }
    func disconnect() async { isConn = false }
    func connected() async -> Bool { isConn }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

// MARK: - Helpers

private func makePCM16Data(_ samples: [Int16]) -> Data {
    var copy = samples
    return Data(bytes: &copy, count: copy.count * MemoryLayout<Int16>.size)
}

private func parseJSONObject(_ raw: String) throws -> [String: Any] {
    let data = try XCTUnwrap(raw.data(using: .utf8))
    return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

// MARK: - 1. PCMPlaybackQueue & AudioCaptureEngine Tests

final class AudioAECAndGptLiveClientTests: XCTestCase {

    // MARK: PCMPlaybackQueue Tests

    func testPCM16ToFloat32ConversionMathAndEdgeCases() throws {
        let samples: [Int16] = [Int16.min, -16384, 0, 16384, Int16.max]
        let pcmData = makePCM16Data(samples)

        let buffer = try XCTUnwrap(PCMPlaybackQueue.makeFloat32Buffer(fromPCM16: pcmData))
        XCTAssertEqual(buffer.format.sampleRate, 24000.0)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(buffer.frameLength, 5)

        let ch = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(ch[0], -1.0, accuracy: 0.0001)
        XCTAssertEqual(ch[1], -0.5, accuracy: 0.0001)
        XCTAssertEqual(ch[2], 0.0, accuracy: 0.0001)
        XCTAssertEqual(ch[3], 0.5, accuracy: 0.0001)
        XCTAssertEqual(ch[4], 32767.0 / 32768.0, accuracy: 0.0001)

        // Empty or single-byte data should return nil safely.
        XCTAssertNil(PCMPlaybackQueue.makeFloat32Buffer(fromPCM16: Data()))
        XCTAssertNil(PCMPlaybackQueue.makeFloat32Buffer(fromPCM16: Data([0x42])))

        // Odd byte length truncates cleanly to whole Int16 frames.
        var oddData = makePCM16Data([16384, -16384])
        oddData.append(0xFF)
        let oddBuf = try XCTUnwrap(PCMPlaybackQueue.makeFloat32Buffer(fromPCM16: oddData))
        XCTAssertEqual(oddBuf.frameLength, 2)
    }

    func testPCMPlaybackQueueEnqueueDequeueCompleteAndFlushZeroTail() throws {
        let queue = PCMPlaybackQueue()
        let chunkA = makePCM16Data([1000, 2000, 3000, 4000])
        let chunkB = makePCM16Data([500, -500, 1000, -1000])

        queue.enqueue(Data()) // ignored
        queue.enqueue(chunkA)
        queue.enqueue(chunkB)

        XCTAssertEqual(queue.pendingChunkCount, 2)
        XCTAssertEqual(queue.inFlightChunkCount, 0)
        XCTAssertEqual(queue.totalQueuedChunkCount, 2)
        XCTAssertEqual(queue.pendingByteCount, chunkA.count + chunkB.count)

        let dequeued1 = try XCTUnwrap(queue.dequeueNextBuffer())
        XCTAssertEqual(dequeued1.buffer.frameLength, 4)
        XCTAssertEqual(queue.pendingChunkCount, 1)
        XCTAssertEqual(queue.inFlightChunkCount, 1)
        XCTAssertEqual(queue.totalQueuedChunkCount, 2)

        let genBeforeFlush = dequeued1.generation

        // Instant Barge-In flush clears both pending and in-flight counts immediately.
        queue.flush()
        XCTAssertEqual(queue.pendingChunkCount, 0)
        XCTAssertEqual(queue.inFlightChunkCount, 0)
        XCTAssertEqual(queue.totalQueuedChunkCount, 0)
        XCTAssertEqual(queue.pendingByteCount, 0)
        XCTAssertEqual(queue.flushCount, 1)
        XCTAssertNotEqual(queue.flushGeneration, genBeforeFlush)

        // Enqueue a fresh post-flush chunk and dequeue it into the new generation.
        queue.enqueue(chunkA)
        let dequeuedPostFlush = try XCTUnwrap(queue.dequeueNextBuffer())
        XCTAssertEqual(queue.inFlightChunkCount, 1)

        // Stale completion callback from the pre-flush generation MUST be ignored!
        queue.markBufferCompleted(generation: genBeforeFlush)
        XCTAssertEqual(queue.inFlightChunkCount, 1)

        // Current generation completion decrements cleanly to 0.
        queue.markBufferCompleted(generation: dequeuedPostFlush.generation)
        XCTAssertEqual(queue.inFlightChunkCount, 0)
        XCTAssertEqual(queue.snapshot().totalCompletedChunks, 1)
    }

    func testPCMPlaybackQueueSchedulerWindowAndFlushStopsPlayerImmediately() {
        let scheduler = MockAudioBufferScheduler(engineRunning: true)
        let queue = PCMPlaybackQueue(maxInFlightChunks: 2, scheduler: scheduler)
        let chunk = makePCM16Data(Array(repeating: 1200, count: 240))

        queue.enqueue(chunk)
        queue.enqueue(chunk)
        queue.enqueue(chunk)

        // Max 2 chunks in flight, 1 waiting in pending queue.
        XCTAssertEqual(scheduler.scheduledCount, 2)
        XCTAssertEqual(queue.inFlightChunkCount, 2)
        XCTAssertEqual(queue.pendingChunkCount, 1)
        XCTAssertTrue(scheduler.isPlaying)

        // Completing one scheduled buffer automatically pumps the 3rd chunk.
        scheduler.completeFirstScheduledBuffer()
        XCTAssertEqual(queue.inFlightChunkCount, 2)
        XCTAssertEqual(queue.pendingChunkCount, 0)

        // Flushing stops the player node, clears queue, and re-arms play() since engine is running.
        queue.flush()
        XCTAssertEqual(scheduler.stopCount, 1)
        XCTAssertTrue(scheduler.isPlaying)
        XCTAssertEqual(queue.pendingChunkCount, 0)
        XCTAssertEqual(queue.inFlightChunkCount, 0)

        // Late callback from previously scheduled buffer after flush does not underflow or corrupt state.
        scheduler.completeFirstScheduledBuffer()
        XCTAssertEqual(queue.inFlightChunkCount, 0)
    }

    func testPCMPlaybackQueueThreadSafetyUnderConcurrentEnqueueAndFlush() {
        let queue = PCMPlaybackQueue(maxPendingChunks: 128)
        let sampleChunk = makePCM16Data(Array(repeating: 4096, count: 160))

        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            if idx % 17 == 0 {
                queue.flush()
            } else if idx % 5 == 0 {
                if let item = queue.dequeueNextBuffer() {
                    queue.markBufferCompleted(generation: item.generation)
                }
            } else {
                queue.enqueue(sampleChunk)
            }
        }

        queue.flush()
        let snap = queue.snapshot()
        XCTAssertEqual(snap.pendingChunkCount, 0)
        XCTAssertEqual(snap.inFlightChunkCount, 0)
        XCTAssertEqual(snap.pendingByteCount, 0)
        XCTAssertGreaterThan(snap.flushCount, 1)
    }

    func testSilenceDetectionHelper() {
        let silence = Data(count: 4800)
        XCTAssertTrue(PCMPlaybackQueue.isSilencePCM16(silence))
        XCTAssertTrue(PCMPlaybackQueue.isSilencePCM16(Data()))

        let faintNoise = makePCM16Data([0, 2, -3, 1, 0])
        XCTAssertFalse(PCMPlaybackQueue.isSilencePCM16(faintNoise, amplitudeThreshold: 0))
        XCTAssertTrue(PCMPlaybackQueue.isSilencePCM16(faintNoise, amplitudeThreshold: 3))

        let speech = makePCM16Data([0, 0, 1200, -900])
        XCTAssertFalse(PCMPlaybackQueue.isSilencePCM16(speech, amplitudeThreshold: 16))
    }

    // MARK: CoreAudio Speaker vs Bluetooth HFP Routing Tests

    func testCoreAudioTransportTypeClassification() {
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeBuiltIn), .builtIn)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeUSB), .wiredOrUSB)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeBluetooth), .bluetooth)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeBluetoothLE), .bluetoothLE)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeAirPlay), .airPlay)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(kAudioDeviceTransportTypeVirtual), .virtual)
        XCTAssertEqual(AudioCaptureEngine.classifyTransportType(0x12345678), .unknown)
    }

    func testSpeakerRouteUsesSingleEngineHardwareAECWithPreVPOutputConnection() {
        let decision = AudioCaptureEngine.resolveRoute(inputTransport: .builtIn, outputTransport: .builtIn)
        XCTAssertEqual(decision.topology, .singleEngineHardwareAEC)
        XCTAssertTrue(decision.voiceProcessingEnabled)
        XCTAssertTrue(decision.preconnectOutputBeforeVP)
        XCTAssertEqual(decision.deferredPlaybackDelayMs, 0)

        let usbDecision = AudioCaptureEngine.resolveRoute(inputTransport: .wiredOrUSB, outputTransport: .wiredOrUSB)
        XCTAssertEqual(usbDecision.topology, .singleEngineHardwareAEC)
        XCTAssertTrue(usbDecision.voiceProcessingEnabled)
        XCTAssertTrue(usbDecision.preconnectOutputBeforeVP)
    }

    func testBluetoothRouteUsesDualEngineSplitWithoutVoiceProcessing() {
        let btOutput = AudioCaptureEngine.resolveRoute(inputTransport: .builtIn, outputTransport: .bluetooth)
        XCTAssertEqual(btOutput.topology, .dualEngineBluetoothSplit)
        XCTAssertFalse(btOutput.voiceProcessingEnabled)
        XCTAssertFalse(btOutput.preconnectOutputBeforeVP)
        XCTAssertGreaterThan(btOutput.deferredPlaybackDelayMs, 0)

        let btInput = AudioCaptureEngine.resolveRoute(inputTransport: .bluetooth, outputTransport: .builtIn)
        XCTAssertEqual(btInput.topology, .dualEngineBluetoothSplit)
        XCTAssertFalse(btInput.voiceProcessingEnabled)

        let btLE = AudioCaptureEngine.resolveRoute(inputTransport: .bluetoothLE, outputTransport: .bluetoothLE)
        XCTAssertEqual(btLE.topology, .dualEngineBluetoothSplit)
        XCTAssertFalse(btLE.voiceProcessingEnabled)
    }

    func testAudioEngineDiagnosticsAndHardwareFreeSelfCheck() {
        let chunks = [
            makePCM16Data(Array(repeating: 1500, count: 480)),
            makePCM16Data(Array(repeating: -1500, count: 480)),
        ]

        let speakerReport = AudioCaptureEngine.runSelfCheck(
            inputTransport: .builtIn,
            outputTransport: .builtIn,
            sampleChunks: chunks
        )
        XCTAssertTrue(speakerReport.passed)
        XCTAssertEqual(speakerReport.routeDecision.topology, .singleEngineHardwareAEC)
        XCTAssertEqual(speakerReport.convertedSampleFrames, 480)
        XCTAssertEqual(speakerReport.pendingBeforeFlush, 2)
        XCTAssertEqual(speakerReport.pendingAfterFlush, 0)
        XCTAssertEqual(speakerReport.inFlightAfterFlush, 0)

        let btReport = AudioCaptureEngine.runSelfCheck(
            inputTransport: .bluetooth,
            outputTransport: .bluetooth,
            sampleChunks: chunks
        )
        XCTAssertTrue(btReport.passed)
        XCTAssertEqual(btReport.routeDecision.topology, .dualEngineBluetoothSplit)
        XCTAssertEqual(btReport.pendingAfterFlush, 0)

        // Verify diagnostics & queue methods on AudioCaptureEngine without starting hardware.
        let engine = AudioCaptureEngine(transportProvider: { (.builtIn, .bluetooth) })
        engine.enqueueOutputPCM16(chunks[0])
        engine.enqueueOutputPCM16(chunks[1])
        let beforeFlush = engine.diagnostics()
        XCTAssertEqual(beforeFlush.routeDecision.topology, .dualEngineBluetoothSplit)
        XCTAssertEqual(beforeFlush.playbackSnapshot.pendingChunkCount, 2)

        engine.flushPlayback()
        let afterFlush = engine.diagnostics()
        XCTAssertEqual(afterFlush.playbackSnapshot.pendingChunkCount, 0)
        XCTAssertEqual(afterFlush.playbackSnapshot.flushCount, 1)
    }

    // MARK: Multi-Channel Capture Normalization (VPIO 9ch Regression) & Silence Watchdog Tests

    private func makeNineChannelDeinterleavedVPIOFormat(sampleRate: Double = 48000.0) throws -> AVAudioFormat {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Unknown | 9))
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
    }

    private func pcm16Stats(_ pcm16Data: Data) -> (sampleCount: Int, maxAbs: Int, nonZeroRatio: Double) {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return (0, 0, 0) }
        var maxAbs = 0
        var nonZero = 0
        pcm16Data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let sample = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                let mag = Int(abs(Int32(sample)))
                if mag > 0 { nonZero += 1 }
                if mag > maxAbs { maxAbs = mag }
            }
        }
        return (sampleCount, maxAbs, Double(nonZero) / Double(sampleCount))
    }

    func testNineChannelDeinterleavedVPIOBufferConvertsToNonZero24kHzMonoPCM16() throws {
        // Matches macOS AUVPAggregate post-VoiceProcessingIO input format on Apple Silicon MacBook Pro:
        // 9 ch, 48000 Hz, Float32, deinterleaved, unknown 9-channel layout (raw AVAudioConverter outputs all zeros).
        let nineChFormat = try makeNineChannelDeinterleavedVPIOFormat(sampleRate: 48000.0)
        XCTAssertEqual(nineChFormat.channelCount, 9)
        XCTAssertEqual(nineChFormat.sampleRate, 48000.0)
        XCTAssertEqual(nineChFormat.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(nineChFormat.isInterleaved)
        XCTAssertEqual(nineChFormat.channelLayout?.layoutTag, kAudioChannelLayoutTag_Unknown | 9)

        let frameCount: AVAudioFrameCount = 4800 // 100 ms @ 48 kHz
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: nineChFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount

        let channelPtrs = try XCTUnwrap(buffer.floatChannelData)
        let freq: Double = 440.0
        let amp: Float = 0.25
        for ch in 0..<9 {
            let dst = channelPtrs[ch]
            for i in 0..<Int(frameCount) {
                dst[i] = amp * Float(sin(2.0 * Double.pi * freq * Double(i) / 48000.0))
            }
        }

        let captureConverter = try AudioCaptureEngine.makeCaptureConverter(from: nineChFormat)
        XCTAssertTrue(captureConverter.extractsChannel0MonoFloat32)
        XCTAssertEqual(captureConverter.converterInputFormat.channelCount, 1)
        XCTAssertEqual(captureConverter.converterInputFormat.sampleRate, 48000.0)
        XCTAssertFalse(captureConverter.converterInputFormat.isInterleaved)

        let pcmData = try XCTUnwrap(
            AudioCaptureEngine.convertCaptureBufferToPCM16(buffer, using: captureConverter)
        )
        let stats = pcm16Stats(pcmData)
        XCTAssertGreaterThan(stats.sampleCount, 2000)
        XCTAssertGreaterThan(stats.maxAbs, 4000, "Expected strong PCM16 peak (~8192 for amp=0.25), got \(stats.maxAbs)")
        XCTAssertGreaterThan(stats.nonZeroRatio, 0.90)
        XCTAssertEqual(AudioCaptureEngine.maxAbsPCM16(pcmData), stats.maxAbs)

        // End-to-end check through AudioCaptureEngine.processInputBuffer: emits non-zero 100ms chunks & no zero-PCM warning.
        let engine = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let emittedChunks = ThreadSafeArray<Data>()
        let diagnostics = ThreadSafeArray<(String, [String: String])>()
        engine.onPCMChunk = { emittedChunks.append($0) }
        engine.onAudioDiagnostic = { event, fields in diagnostics.append((event, fields)) }

        let freshConverter = try AudioCaptureEngine.makeCaptureConverter(from: nineChFormat)
        engine.processInputBuffer(buffer, captureConverter: freshConverter, vpEnabled: true)
        engine.processInputBuffer(buffer, captureConverter: freshConverter, vpEnabled: true)

        let chunks = emittedChunks.snapshot()
        XCTAssertGreaterThanOrEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, AudioCaptureEngine.chunkBytes)
        XCTAssertGreaterThan(AudioCaptureEngine.maxAbsPCM16(chunks[0]), 4000)
        XCTAssertTrue(diagnostics.snapshot().isEmpty)
    }

    func testMonoAndTwoChannelInterleavedFloat32CaptureConversionAndMetering() throws {
        let frameCount: AVAudioFrameCount = 4800 // 100 ms @ 48 kHz
        let freq: Double = 440.0
        let amp: Float = 0.25

        // 1. Standard 1-channel 48 kHz Float32
        let monoFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48000.0,
            channels: 1,
            interleaved: false
        ))
        let monoBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameCount))
        monoBuffer.frameLength = frameCount
        let monoPtr = try XCTUnwrap(monoBuffer.floatChannelData?[0])
        for i in 0..<Int(frameCount) {
            monoPtr[i] = amp * Float(sin(2.0 * Double.pi * freq * Double(i) / 48000.0))
        }

        let monoConverter = try AudioCaptureEngine.makeCaptureConverter(from: monoFormat)
        XCTAssertFalse(monoConverter.extractsChannel0MonoFloat32)
        let monoPCM = try XCTUnwrap(
            AudioCaptureEngine.convertCaptureBufferToPCM16(monoBuffer, using: monoConverter)
        )
        let monoStats = pcm16Stats(monoPCM)
        XCTAssertGreaterThan(monoStats.sampleCount, 2000)
        XCTAssertGreaterThan(monoStats.maxAbs, 4000)
        XCTAssertGreaterThan(monoStats.nonZeroRatio, 0.90)

        // 2. 2-channel interleaved 48 kHz Float32 (signal on ch0, silence on ch1)
        let stereoInterleavedFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48000.0,
            channels: 2,
            interleaved: true
        ))
        let stereoBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoInterleavedFormat, frameCapacity: frameCount))
        stereoBuffer.frameLength = frameCount
        let interleavedPtr = try XCTUnwrap(stereoBuffer.floatChannelData?[0])
        for i in 0..<Int(frameCount) {
            interleavedPtr[i * 2] = amp * Float(sin(2.0 * Double.pi * freq * Double(i) / 48000.0))
            interleavedPtr[i * 2 + 1] = 0.0
        }

        // Verify computeMeter uses channel stride for interleaved Float32 (exact ch0 RMS = amp / sqrt(2) ≈ 0.1768)
        let meter = AudioCaptureEngine.computeMeter(stereoBuffer)
        XCTAssertEqual(meter.rms, amp / sqrt(2.0), accuracy: 0.01)
        XCTAssertEqual(meter.peak, amp, accuracy: 0.01)

        let stereoConverter = try AudioCaptureEngine.makeCaptureConverter(from: stereoInterleavedFormat)
        XCTAssertTrue(stereoConverter.extractsChannel0MonoFloat32)
        let stereoPCM = try XCTUnwrap(
            AudioCaptureEngine.convertCaptureBufferToPCM16(stereoBuffer, using: stereoConverter)
        )
        let stereoStats = pcm16Stats(stereoPCM)
        XCTAssertGreaterThan(stereoStats.sampleCount, 2000)
        XCTAssertGreaterThan(stereoStats.maxAbs, 4000)
        XCTAssertGreaterThan(stereoStats.nonZeroRatio, 0.90)

        // 3. Non-Float32 multi-channel fallback (2ch 48 kHz Int16 interleaved) sets channelMap = [0]
        let int16StereoFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 48000.0,
            channels: 2,
            interleaved: true
        ))
        let int16Buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: int16StereoFormat, frameCapacity: frameCount))
        int16Buffer.frameLength = frameCount
        let int16Ptr = try XCTUnwrap(int16Buffer.int16ChannelData?[0])
        for i in 0..<Int(frameCount) {
            let sample = Int16(Double(amp) * 32767.0 * sin(2.0 * Double.pi * freq * Double(i) / 48000.0))
            int16Ptr[i * 2] = sample
            int16Ptr[i * 2 + 1] = 0
        }

        let int16Converter = try AudioCaptureEngine.makeCaptureConverter(from: int16StereoFormat)
        XCTAssertFalse(int16Converter.extractsChannel0MonoFloat32)
        XCTAssertEqual(int16Converter.converter.channelMap, [0])
        let int16PCM = try XCTUnwrap(
            AudioCaptureEngine.convertCaptureBufferToPCM16(int16Buffer, using: int16Converter)
        )
        let int16Stats = pcm16Stats(int16PCM)
        XCTAssertGreaterThan(int16Stats.sampleCount, 2000)
        XCTAssertGreaterThan(int16Stats.maxAbs, 4000)
    }

    func testSilenceOutputWatchdogTriggersOneShotWarningAfter20ConsecutiveZeroPCMBuffers() throws {
        // 1. Pure state machine checks
        var watchdog = AudioZeroPCMWatchdog()
        XCTAssertEqual(watchdog.thresholdBuffers, 20)

        // 19 loud-input zero-PCM buffers do not trigger yet
        for _ in 0..<19 {
            XCTAssertFalse(watchdog.observe(isMuted: false, inputRMS: 0.05, outputPCM16Peak: 0))
        }
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 19)
        XCTAssertFalse(watchdog.warningEmitted)

        // Any valid non-zero PCM resets the consecutive streak
        XCTAssertFalse(watchdog.observe(isMuted: false, inputRMS: 0.05, outputPCM16Peak: 512))
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 0)

        // Quiet ambient input (<= 0.005) does not trigger even with zero PCM output
        for _ in 0..<25 {
            XCTAssertFalse(watchdog.observe(isMuted: false, inputRMS: 0.004, outputPCM16Peak: 0))
        }
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 0)

        // Muted input does not trigger even with high input RMS
        for _ in 0..<25 {
            XCTAssertFalse(watchdog.observe(isMuted: true, inputRMS: 0.2, outputPCM16Peak: 0))
        }
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 0)

        // 20 consecutive non-muted loud buffers with zero PCM output trigger exactly once
        for i in 1...25 {
            let fired = watchdog.observe(isMuted: false, inputRMS: 0.08, outputPCM16Peak: 0)
            XCTAssertEqual(fired, i == 20, "Expected one-shot trigger on buffer 20, got \(fired) at buffer \(i)")
        }
        XCTAssertTrue(watchdog.warningEmitted)

        // Reset re-arms for a new capture session
        watchdog.reset()
        XCTAssertFalse(watchdog.warningEmitted)
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 0)

        // 2. AudioCaptureEngine diagnostic callback integration check
        let nineChFormat = try makeNineChannelDeinterleavedVPIOFormat(sampleRate: 48000.0)
        let engine = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let events = ThreadSafeArray<(String, [String: String])>()
        engine.onAudioDiagnostic = { event, fields in
            events.append((event, fields))
        }

        for _ in 0..<25 {
            engine.evaluateZeroPCMWatchdog(
                isMuted: false,
                inputRMS: 0.06,
                inputPeak: 0.20,
                outputPCM16Peak: 0,
                format: nineChFormat,
                routeTopology: AudioEngineTopology.singleEngineHardwareAEC.rawValue,
                vpEnabled: true
            )
        }

        let captured = events.snapshot()
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured[0].0, "audio.zero_pcm_warning")
        XCTAssertEqual(captured[0].1["consecutive_buffers"], "20")
        XCTAssertEqual(captured[0].1["input_channels"], "9")
        XCTAssertEqual(captured[0].1["sample_rate"], "48000")
        XCTAssertEqual(captured[0].1["interleaved"], "false")
        XCTAssertEqual(captured[0].1["vp_enabled"], "true")
        XCTAssertEqual(captured[0].1["route_topology"], AudioEngineTopology.singleEngineHardwareAEC.rawValue)
    }

    // MARK: - 2. GptLiveClient & AuthProvider Protocol Tests

    func testGptLiveURLConstructionAndRequiredPreviewHeader() async throws {
        let url = try AuthProvider.buildGptLiveURL(
            projectEndpoint: "https://my-foundry.services.ai.azure.com/api/projects/skydive-proj/",
            agentName: "copilot-skydive-live",
            apiVersion: "v1"
        )
        XCTAssertEqual(
            url.absoluteString,
            "wss://my-foundry.services.ai.azure.com/api/projects/skydive-proj/agents/copilot-skydive-live/endpoint/protocols/voice/live/sessions?api-version=v1"
        )

        let custom = try AuthProvider.buildGptLiveURL(
            projectEndpoint: nil,
            agentName: "ignored",
            customURL: "wss://custom.example.com/live?api-version=v1"
        )
        XCTAssertEqual(custom.absoluteString, "wss://custom.example.com/live?api-version=v1")

        XCTAssertThrowsError(try AuthProvider.buildGptLiveURL(projectEndpoint: nil, agentName: "copilot-skydive-live"))

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip-eastus2.services.ai.azure.com/api/projects/skydive",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.test",
        ])
        XCTAssertTrue(cfg.isGptLiveBackend)
        XCTAssertEqual(cfg.gptLiveAgentName, "copilot-skydive-live")
        XCTAssertEqual(cfg.gptLiveApiVersion, "v1")

        let auth = AuthProvider(config: cfg)
        let target = try await auth.gptLiveTarget()
        XCTAssertEqual(
            target.url.absoluteString,
            "wss://tip-eastus2.services.ai.azure.com/api/projects/skydive/agents/copilot-skydive-live/endpoint/protocols/voice/live/sessions?api-version=v1"
        )
        XCTAssertEqual(target.headers["Authorization"], "Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.test")
        XCTAssertEqual(target.headers["Foundry-Features"], "VoiceAgents=V1Preview")

        let request = GptLiveClient.buildWebSocketRequest(url: target.url, headers: target.headers)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Foundry-Features"), "VoiceAgents=V1Preview")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.test")
    }

    func testGptLiveTLS12CompatibilityPolicy() throws {
        let tipURL = try XCTUnwrap(URL(string: "wss://tip-resource.services.ai.azure.com/api/projects/p/agents/a/endpoint/protocols/voice/live/sessions?api-version=v1"))
        let otherURL = try XCTUnwrap(URL(string: "wss://example.com/sessions"))

        // Defaults to TLS 1.2 max for *.services.ai.azure.com TIP endpoints.
        XCTAssertTrue(GptLiveClient.shouldUseTLSMax12(for: tipURL, explicitOverride: nil))
        let tipCfg = GptLiveClient.makeURLSessionConfiguration(for: tipURL, explicitTLSMax12: nil)
        XCTAssertEqual(tipCfg.tlsMaximumSupportedProtocolVersion, .TLSv12)

        // Non-Foundry hosts do not cap TLS unless explicitly requested via SKYDIVE_TLS_MAX_12=1.
        XCTAssertFalse(GptLiveClient.shouldUseTLSMax12(for: otherURL, explicitOverride: nil))
        XCTAssertTrue(GptLiveClient.shouldUseTLSMax12(for: otherURL, explicitOverride: true))
        XCTAssertFalse(GptLiveClient.shouldUseTLSMax12(for: tipURL, explicitOverride: false))

        let forcedCfg = GptLiveClient.makeURLSessionConfiguration(for: otherURL, explicitTLSMax12: true)
        XCTAssertEqual(forcedCfg.tlsMaximumSupportedProtocolVersion, .TLSv12)

        let envOn = EnvConfig(values: ["SKYDIVE_TLS_MAX_12": "1"])
        XCTAssertEqual(envOn.explicitTLSMax12, true)
        let envOff = EnvConfig(values: ["SKYDIVE_TLS_MAX_12": "0"])
        XCTAssertEqual(envOff.explicitTLSMax12, false)
    }

    func testGptLiveOutboundAudioHeartbeatUserTextAndMultimodalToolOutputs() async throws {
        let sent = ThreadSafeArray<String>()
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip.services.ai.azure.com/api/projects/demo",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "token-abc",
        ])
        let client = GptLiveClient(
            config: cfg,
            auth: AuthProvider(config: cfg),
            silenceHeartbeatEnabled: true,
            outboundSenderOverride: { raw in
                sent.append(raw)
            }
        )

        // 1. Real microphone PCM16 -> session.input_audio.append
        let pcm = makePCM16Data([100, -100, 200, -200])
        await client.appendAudioPCM16(pcm)
        let audioFrame = try parseJSONObject(try XCTUnwrap(sent.snapshot().last))
        XCTAssertEqual(audioFrame["type"] as? String, "session.input_audio.append")
        XCTAssertEqual(audioFrame["audio"] as? String, pcm.base64EncodedString())

        // 2. Silence heartbeat is suppressed immediately after real audio, then fires after >=200ms gap.
        let now = Date()
        let countBeforeEarlyTick = sent.snapshot().count
        await client.tickSilenceHeartbeatForTesting(now: now.addingTimeInterval(0.05))
        XCTAssertEqual(sent.snapshot().count, countBeforeEarlyTick)

        await client.tickSilenceHeartbeatForTesting(now: now.addingTimeInterval(0.35))
        XCTAssertEqual(sent.snapshot().count, countBeforeEarlyTick + 1)
        let silenceFrame = try parseJSONObject(try XCTUnwrap(sent.snapshot().last))
        XCTAssertEqual(silenceFrame["type"] as? String, "session.input_audio.append")
        XCTAssertEqual(silenceFrame["audio"] as? String, GptLiveClient.silenceChunkBase64)

        // 3. Proactive text + JPEG frame -> response.item.create (message) + response.create
        sent.clear()
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        try await client.sendUserText("帮我看下这个页面", attachedJPEG: jpeg, triggerResponse: true)
        let userFrames = sent.snapshot()
        XCTAssertEqual(userFrames.count, 2)
        let userItemPayload = try parseJSONObject(userFrames[0])
        XCTAssertEqual(userItemPayload["type"] as? String, "response.item.create")
        let userItem = try XCTUnwrap(userItemPayload["item"] as? [String: Any])
        XCTAssertEqual(userItem["type"] as? String, "message")
        XCTAssertEqual(userItem["role"] as? String, "user")
        let userContent = try XCTUnwrap(userItem["content"] as? [[String: Any]])
        XCTAssertEqual(userContent.count, 2)
        XCTAssertEqual(userContent[0]["type"] as? String, "input_text")
        XCTAssertEqual(userContent[0]["text"] as? String, "帮我看下这个页面")
        XCTAssertEqual(userContent[1]["type"] as? String, "input_image")
        XCTAssertEqual(userContent[1]["image_url"] as? String, "data:image/jpeg;base64,\(jpeg.base64EncodedString())")

        let createPayload = try parseJSONObject(userFrames[1])
        XCTAssertEqual(createPayload["type"] as? String, "response.create")

        // 4. Plain tool output (no JPEG) -> string output
        sent.clear()
        try await client.sendToolOutput(callID: "call_text_1", outputJSON: "{\"ok\":true}", attachedJPEG: nil, triggerResponse: false)
        XCTAssertEqual(sent.snapshot().count, 1)
        let plainToolPayload = try parseJSONObject(sent.snapshot()[0])
        XCTAssertEqual(plainToolPayload["type"] as? String, "response.item.create")
        let plainToolItem = try XCTUnwrap(plainToolPayload["item"] as? [String: Any])
        XCTAssertEqual(plainToolItem["type"] as? String, "function_call_output")
        XCTAssertEqual(plainToolItem["call_id"] as? String, "call_text_1")
        XCTAssertEqual(plainToolItem["output"] as? String, "{\"ok\":true}")

        // 5. Multimodal tool output (with JPEG) -> array [input_text, input_image] + response.create
        sent.clear()
        try await client.sendToolOutput(callID: "call_img_2", outputJSON: "{\"ok\":true,\"app\":\"Safari\"}", attachedJPEG: jpeg, triggerResponse: true)
        let toolFrames = sent.snapshot()
        XCTAssertEqual(toolFrames.count, 2)
        let mmPayload = try parseJSONObject(toolFrames[0])
        XCTAssertEqual(mmPayload["type"] as? String, "response.item.create")
        let mmItem = try XCTUnwrap(mmPayload["item"] as? [String: Any])
        XCTAssertEqual(mmItem["type"] as? String, "function_call_output")
        XCTAssertEqual(mmItem["call_id"] as? String, "call_img_2")
        let mmOutput = try XCTUnwrap(mmItem["output"] as? [[String: Any]])
        XCTAssertEqual(mmOutput.count, 2)
        XCTAssertEqual(mmOutput[0]["type"] as? String, "input_text")
        XCTAssertEqual(mmOutput[0]["text"] as? String, "{\"ok\":true,\"app\":\"Safari\"}")
        XCTAssertEqual(mmOutput[1]["type"] as? String, "input_image")
        XCTAssertEqual(mmOutput[1]["image_url"] as? String, "data:image/jpeg;base64,\(jpeg.base64EncodedString())")
        let mmTrigger = try parseJSONObject(toolFrames[1])
        XCTAssertEqual(mmTrigger["type"] as? String, "response.create")

        // 6. cancelResponse is a safe no-op on GPT Live (never sends unsupported response.cancel).
        sent.clear()
        await client.cancelResponse()
        XCTAssertTrue(sent.snapshot().isEmpty)
    }

    func testGptLiveInboundEventParsingAndTrailingSilenceSuppression() async throws {
        let events = ThreadSafeArray<RealtimeEvent>()
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip.services.ai.azure.com/api/projects/demo",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "token-abc",
            "SKYDIVE_OUTPUT_AUDIO": "1",
        ])
        let client = GptLiveClient(
            config: cfg,
            auth: AuthProvider(config: cfg),
            silenceHeartbeatEnabled: false,
            trailingSilenceThreshold: 2,
            outboundSenderOverride: { _ in }
        )
        await client.setEventHandler { event in
            events.append(event)
        }

        // session.started
        await client.injectServerMessageForTesting(#"{"type":"session.started","session":{"id":"sess_live_42"}}"#)
        let sid = await client.currentSessionID()
        let started = await client.isSessionStarted
        XCTAssertEqual(sid, "sess_live_42")
        XCTAssertTrue(started)

        // speech_started / speech_stopped / input_transcript
        await client.injectServerMessageForTesting(#"{"type":"session.input_audio.speech_started"}"#)
        await client.injectServerMessageForTesting(#"{"type":"session.input_transcript.delta","delta":"打开"}"#)
        await client.injectServerMessageForTesting(#"{"type":"session.input_transcript.done","transcript":"打开设置"}"#)
        await client.injectServerMessageForTesting(#"{"type":"session.input_audio.speech_stopped"}"#)

        // session.output_audio.delta: 1 voiced chunk + 3 silent chunks -> 3rd silent chunk suppressed (threshold=2)
        let voicedPCM = makePCM16Data([1200, -1200, 800, -800])
        let silentPCM = Data(count: 8)
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(voicedPCM.base64EncodedString())\"}")
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(silentPCM.base64EncodedString())\"}")
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(silentPCM.base64EncodedString())\"}")
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(silentPCM.base64EncodedString())\"}")

        // Nested response.event: response.created, output_text.delta/done, function_call, response.done
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.created","response":{"id":"resp_1"}}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_text.delta","delta":"好的，"}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_text.done","text":"好的，我来帮你看屏幕。"}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_item.done","item":{"type":"function_call","call_id":"call_cap_1","name":"capture_screen","arguments":"{\"fresh\":true}"}}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.done","response":{"id":"resp_1","status":"completed"}}}"#)

        // error & session.closed
        await client.injectServerMessageForTesting(#"{"type":"error","error":{"message":"rate limit hit"}}"#)
        await client.injectServerMessageForTesting(#"{"type":"session.closed","reason":"server shutdown"}"#)

        let received = events.snapshot()
        var connectedBackends: [String] = []
        var speechStartedCount = 0
        var speechStoppedCount = 0
        var userTranscripts: [(String, Bool)] = []
        var audioDeltas: [Data] = []
        var textDeltas: [String] = []
        var textDones: [String] = []
        var functionCalls: [(String, String, String)] = []
        var responseCreatedCount = 0
        var responseDoneCount = 0
        var errors: [String] = []
        var disconnects: [String] = []

        for e in received {
            switch e {
            case .connected(let backend): connectedBackends.append(backend)
            case .speechStarted: speechStartedCount += 1
            case .speechStopped: speechStoppedCount += 1
            case .userTranscript(let t, let isFinal): userTranscripts.append((t, isFinal))
            case .assistantAudioDelta(let d): audioDeltas.append(d)
            case .responseCreated: responseCreatedCount += 1
            case .assistantTextDelta(let d): textDeltas.append(d)
            case .assistantTextDone(let d): textDones.append(d)
            case .functionCall(let id, let name, let args): functionCalls.append((id, name, args))
            case .responseDone: responseDoneCount += 1
            case .error(let msg): errors.append(msg)
            case .disconnected(let reason): disconnects.append(reason)
            }
        }

        XCTAssertEqual(connectedBackends, ["GPT Live"])
        XCTAssertEqual(speechStartedCount, 1)
        XCTAssertEqual(speechStoppedCount, 1)
        XCTAssertEqual(userTranscripts.count, 2)
        XCTAssertEqual(userTranscripts[0].0, "打开")
        XCTAssertEqual(userTranscripts[0].1, false)
        XCTAssertEqual(userTranscripts[1].0, "打开设置")
        XCTAssertEqual(userTranscripts[1].1, true)
        // 1 voiced + 2 allowed silent chunks (3rd silent chunk dropped)
        XCTAssertEqual(audioDeltas.count, 3)
        XCTAssertEqual(audioDeltas[0], voicedPCM)
        XCTAssertEqual(responseCreatedCount, 1)
        XCTAssertEqual(textDeltas, ["好的，"])
        XCTAssertEqual(textDones, ["好的，我来帮你看屏幕。"])
        XCTAssertEqual(functionCalls.count, 1)
        XCTAssertEqual(functionCalls[0].0, "call_cap_1")
        XCTAssertEqual(functionCalls[0].1, "capture_screen")
        XCTAssertEqual(functionCalls[0].2, #"{"fresh":true}"#)
        XCTAssertEqual(responseDoneCount, 1)
        XCTAssertEqual(errors, ["rate limit hit"])
        XCTAssertEqual(disconnects, ["server shutdown"])
    }

    // MARK: - 3. AgentSession Backend Selection & Full-Duplex Barge-In Wiring

    @MainActor
    func testAgentSessionSelectsGptLiveOrVoiceLiveTransportByBackendConfig() {
        let gptConfig = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip.services.ai.azure.com/api/projects/demo",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "tok",
        ])
        let gptTransport = AgentSession.makeDefaultTransport(config: gptConfig, auth: AuthProvider(config: gptConfig))
        XCTAssertTrue(gptTransport is GptLiveClient)

        let voiceLiveConfig = EnvConfig(values: [
            "SKYDIVE_BACKEND": "voicelive",
        ])
        let vlTransport = AgentSession.makeDefaultTransport(config: voiceLiveConfig, auth: AuthProvider(config: voiceLiveConfig))
        XCTAssertTrue(vlTransport is RealtimeClient)

        // Default (unset SKYDIVE_BACKEND) remains 100% Voice Live backward compatible.
        let defaultConfig = EnvConfig(values: [:])
        XCTAssertFalse(defaultConfig.isGptLiveBackend)
        let defaultTransport = AgentSession.makeDefaultTransport(config: defaultConfig, auth: AuthProvider(config: defaultConfig))
        XCTAssertTrue(defaultTransport is RealtimeClient)
    }

    @MainActor
    func testAgentSessionRoutesAssistantAudioDeltaToPlaybackQueueAndFlushesOnBargeIn() throws {
        let state = AppState()
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_OUTPUT_AUDIO": "1",
        ])
        let audio = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: NoOpRealtimeTransport(),
            audio: audio,
            taskStore: store,
            captureFrameHook: { _ in nil },
            audioStartHook: {}
        )

        XCTAssertEqual(state.backendLabel, "GPT Live")

        state.phase = .thinking
        let pcmChunk = makePCM16Data(Array(repeating: 2500, count: 480))
        session.dispatchEventForTesting(.assistantAudioDelta(pcmChunk))
        session.dispatchEventForTesting(.assistantAudioDelta(pcmChunk))

        XCTAssertEqual(state.phase, .responding)
        XCTAssertEqual(audio.playbackQueue.pendingChunkCount, 2)

        // User starts speaking -> .speechStarted must immediately flush playback queue (zero-tail Barge-In).
        session.dispatchEventForTesting(.speechStarted)
        XCTAssertEqual(audio.playbackQueue.pendingChunkCount, 0)
        XCTAssertEqual(audio.playbackQueue.inFlightChunkCount, 0)
        XCTAssertEqual(audio.playbackQueue.flushCount, 1)

        // Manual interrupt() also immediately flushes queued assistant audio.
        session.dispatchEventForTesting(.assistantAudioDelta(pcmChunk))
        XCTAssertEqual(audio.playbackQueue.pendingChunkCount, 1)
        session.interrupt()
        XCTAssertEqual(audio.playbackQueue.pendingChunkCount, 0)
        XCTAssertEqual(audio.playbackQueue.flushCount, 2)
    }

    @MainActor
    func testAgentSessionWiresAudioDiagnosticsIntoBlackboxTelemetry() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-audio-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let telemetry = TelemetryLogger(
            config: EnvConfig(values: [:]),
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let state = AppState()
        let audio = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: NoOpRealtimeTransport(),
            audio: audio,
            telemetry: telemetry,
            taskStore: store,
            captureFrameHook: { _ in nil },
            audioStartHook: {}
        )
        _ = session // keep session alive while MainActor diagnostic task flushes

        let nineChFormat = try makeNineChannelDeinterleavedVPIOFormat(sampleRate: 48000.0)
        for _ in 0..<20 {
            audio.evaluateZeroPCMWatchdog(
                isMuted: false,
                inputRMS: 0.05,
                inputPeak: 0.15,
                outputPCM16Peak: 0,
                format: nineChFormat,
                routeTopology: AudioEngineTopology.singleEngineHardwareAEC.rawValue,
                vpEnabled: true
            )
        }

        // Allow MainActor Task enqueued by onAudioDiagnostic to append to events.jsonl.
        try await Task.sleep(nanoseconds: 50_000_000)

        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        let lines = raw.split(separator: "\n").map(String.init)
        let warningLines = lines.filter { $0.contains("\"audio.zero_pcm_warning\"") }
        XCTAssertEqual(warningLines.count, 1)
        let payload = try parseJSONObject(try XCTUnwrap(warningLines.first))
        XCTAssertEqual(payload["name"] as? String, "audio.zero_pcm_warning")
        XCTAssertEqual(payload["input_channels"] as? String, "9")
        XCTAssertEqual(payload["sample_rate"] as? String, "48000")
        XCTAssertEqual(payload["interleaved"] as? String, "false")
        XCTAssertEqual(payload["vp_enabled"] as? String, "true")
        XCTAssertEqual(payload["route_topology"] as? String, AudioEngineTopology.singleEngineHardwareAEC.rawValue)
    }
}
