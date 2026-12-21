import AVFoundation
import Accelerate
import CoreAudio
import Foundation

/// Classified CoreAudio device transport category used for AEC vs Bluetooth routing decisions.
public enum AudioTransportKind: String, Sendable, Equatable {
    case builtIn
    case wiredOrUSB
    case bluetooth
    case bluetoothLE
    case airPlay
    case virtual
    case unknown

    public var isBluetooth: Bool {
        self == .bluetooth || self == .bluetoothLE
    }
}

/// Active audio graph topology selected by `AudioCaptureEngine`.
public enum AudioEngineTopology: String, Sendable, Equatable {
    /// Speaker / wired route: single `AVAudioEngine` with pre-VP output wiring + Apple `VoiceProcessingIO` hardware AEC.
    case singleEngineHardwareAEC
    /// Bluetooth HFP/A2DP route: capture engine without VP + separate deferred playback engine to avoid CoreAudio HFP crashes.
    case dualEngineBluetoothSplit
}

/// Pure, unit-testable decision produced from current input/output CoreAudio transports.
public struct AudioRouteDecision: Sendable, Equatable {
    public let inputTransport: AudioTransportKind
    public let outputTransport: AudioTransportKind
    public let topology: AudioEngineTopology
    public let voiceProcessingEnabled: Bool
    /// When true, read hardware output format and connect `playerNode -> mainMixerNode -> outputNode`
    /// BEFORE enabling `setVoiceProcessingEnabled(true)` (avoids CoreAudio `-10875` crash).
    public let preconnectOutputBeforeVP: Bool
    /// Delay before bringing up the second playback engine on Bluetooth routes so HFP profile switching settles.
    public let deferredPlaybackDelayMs: Int
    public let reason: String

    public init(
        inputTransport: AudioTransportKind,
        outputTransport: AudioTransportKind,
        topology: AudioEngineTopology,
        voiceProcessingEnabled: Bool,
        preconnectOutputBeforeVP: Bool,
        deferredPlaybackDelayMs: Int,
        reason: String
    ) {
        self.inputTransport = inputTransport
        self.outputTransport = outputTransport
        self.topology = topology
        self.voiceProcessingEnabled = voiceProcessingEnabled
        self.preconnectOutputBeforeVP = preconnectOutputBeforeVP
        self.deferredPlaybackDelayMs = deferredPlaybackDelayMs
        self.reason = reason
    }
}

/// Lightweight diagnostic snapshot of the full-duplex audio pipeline.
public struct AudioPipelineDiagnostics: Sendable, Equatable {
    public let isRunning: Bool
    public let isPlaybackOnly: Bool
    public let isMuted: Bool
    public let routeDecision: AudioRouteDecision
    public let voiceProcessingActive: Bool
    public let separatePlaybackEngineActive: Bool
    public let configChangeRecoveryCount: Int
    public let playbackSnapshot: PCMPlaybackSnapshot

    public init(
        isRunning: Bool,
        isPlaybackOnly: Bool,
        isMuted: Bool,
        routeDecision: AudioRouteDecision,
        voiceProcessingActive: Bool,
        separatePlaybackEngineActive: Bool,
        configChangeRecoveryCount: Int,
        playbackSnapshot: PCMPlaybackSnapshot
    ) {
        self.isRunning = isRunning
        self.isPlaybackOnly = isPlaybackOnly
        self.isMuted = isMuted
        self.routeDecision = routeDecision
        self.voiceProcessingActive = voiceProcessingActive
        self.separatePlaybackEngineActive = separatePlaybackEngineActive
        self.configChangeRecoveryCount = configChangeRecoveryCount
        self.playbackSnapshot = playbackSnapshot
    }
}

/// Deterministic hardware-independent self-check summary for tests and diagnostics.
public struct AudioSelfCheckReport: Sendable, Equatable {
    public let routeDecision: AudioRouteDecision
    public let enqueuedChunks: Int
    public let convertedSampleFrames: Int
    public let pendingBeforeFlush: Int
    public let pendingAfterFlush: Int
    public let inFlightAfterFlush: Int
    public let passed: Bool

    public init(
        routeDecision: AudioRouteDecision,
        enqueuedChunks: Int,
        convertedSampleFrames: Int,
        pendingBeforeFlush: Int,
        pendingAfterFlush: Int,
        inFlightAfterFlush: Int,
        passed: Bool
    ) {
        self.routeDecision = routeDecision
        self.enqueuedChunks = enqueuedChunks
        self.convertedSampleFrames = convertedSampleFrames
        self.pendingBeforeFlush = pendingBeforeFlush
        self.pendingAfterFlush = pendingAfterFlush
        self.inFlightAfterFlush = inFlightAfterFlush
        self.passed = passed
    }
}

/// Full-duplex macOS CoreAudio capture + playback engine:
/// - Captures microphone audio, resamples to 24 kHz mono PCM16, emits 100 ms chunks and 60 Hz vDSP RMS/Peak meters.
/// - Plays back 24 kHz mono PCM16 via `AVAudioPlayerNode` backed by an interruptible `PCMPlaybackQueue`.
/// - On non-Bluetooth speaker/wired routes, pre-connects `playerNode -> mainMixerNode -> outputNode` using real
///   hardware output format BEFORE enabling `inputNode.setVoiceProcessingEnabled(true)` to avoid CoreAudio `-10875`.
/// - On Bluetooth HFP/A2DP routes, disables VP on the capture engine and isolates playback on a separate deferred
///   `AVAudioEngine`, observing `.AVAudioEngineConfigurationChange` for automatic route recovery.
public final class AudioCaptureEngine: @unchecked Sendable {
    public static let targetSampleRate: Double = 24000.0
    public static let chunkBytes: Int = 2400 * 2 // 100 ms @ 24 kHz PCM16 mono
    public static let defaultBluetoothPlaybackDelayMs: Int = 250

    public let playbackQueue: PCMPlaybackQueue

    private let transportProvider: @Sendable () -> (input: AudioTransportKind, output: AudioTransportKind)
    private let lock = NSLock()
    private static let engineQueueKey = DispatchSpecificKey<UInt8>()
    private let engineQueue: DispatchQueue

    private var captureEngine: AVAudioEngine?
    private var playbackEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configObservers: [NSObjectProtocol] = []
    private var recoveryWorkItem: DispatchWorkItem?
    private var deferredPlaybackWorkItem: DispatchWorkItem?

    private var engineEpoch: UInt64 = 0
    private var isRunning = false
    private var isPlaybackOnly = false
    private var isMuted = false
    private var voiceProcessingActive = false
    private var separatePlaybackEngineActive = false
    private var configChangeRecoveryCount = 0
    private var currentRouteDecision: AudioRouteDecision

    private var pendingPCM = Data()
    private var lastMeterTime: CFAbsoluteTime = 0
    private var smoothedLevel: Float = 0

    public var onPCMChunk: ((Data) -> Void)?
    public var onAudioLevel: ((Float, Float) -> Void)?

    public init(
        playbackQueue: PCMPlaybackQueue = PCMPlaybackQueue(),
        transportProvider: (@Sendable () -> (input: AudioTransportKind, output: AudioTransportKind))? = nil
    ) {
        self.playbackQueue = playbackQueue
        let queue = DispatchQueue(label: "copilot.skydive.audio.engine", qos: .userInitiated)
        queue.setSpecific(key: Self.engineQueueKey, value: 1)
        self.engineQueue = queue
        let resolvedProvider = transportProvider ?? { Self.currentSystemTransports() }
        self.transportProvider = resolvedProvider
        let initial = resolvedProvider()
        self.currentRouteDecision = Self.resolveRoute(
            inputTransport: initial.input,
            outputTransport: initial.output
        )
    }

    deinit {
        stop()
    }

    // MARK: - CoreAudio Transport Inspection & Route Decision

    public static func defaultDeviceTransportType(selector: AudioObjectPropertySelector) -> UInt32? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var deviceAddr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let devStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &deviceAddr,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard devStatus == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let transportStatus = AudioObjectGetPropertyData(
            deviceID,
            &transportAddr,
            0,
            nil,
            &transportSize,
            &transportType
        )
        guard transportStatus == noErr else { return nil }
        return transportType
    }

    public static func classifyTransportType(_ rawType: UInt32) -> AudioTransportKind {
        switch rawType {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeBluetooth:
            return .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE:
            return .bluetoothLE
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate:
            return .virtual
        case kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeAVB:
            return .wiredOrUSB
        default:
            return .unknown
        }
    }

    public static func currentSystemTransports() -> (input: AudioTransportKind, output: AudioTransportKind) {
        let inputRaw = defaultDeviceTransportType(selector: kAudioHardwarePropertyDefaultInputDevice)
        let outputRaw = defaultDeviceTransportType(selector: kAudioHardwarePropertyDefaultOutputDevice)
        return (
            input: inputRaw.map(classifyTransportType) ?? .unknown,
            output: outputRaw.map(classifyTransportType) ?? .unknown
        )
    }

    public static func resolveRoute(
        inputTransport: AudioTransportKind,
        outputTransport: AudioTransportKind
    ) -> AudioRouteDecision {
        if inputTransport.isBluetooth || outputTransport.isBluetooth {
            return AudioRouteDecision(
                inputTransport: inputTransport,
                outputTransport: outputTransport,
                topology: .dualEngineBluetoothSplit,
                voiceProcessingEnabled: false,
                preconnectOutputBeforeVP: false,
                deferredPlaybackDelayMs: defaultBluetoothPlaybackDelayMs,
                reason: "Bluetooth route detected (\(inputTransport.rawValue)/\(outputTransport.rawValue)); splitting capture and playback across two AVAudioEngines with VoiceProcessingIO disabled"
            )
        }
        return AudioRouteDecision(
            inputTransport: inputTransport,
            outputTransport: outputTransport,
            topology: .singleEngineHardwareAEC,
            voiceProcessingEnabled: true,
            preconnectOutputBeforeVP: true,
            deferredPlaybackDelayMs: 0,
            reason: "Non-Bluetooth route (\(inputTransport.rawValue)/\(outputTransport.rawValue)); using single AVAudioEngine with pre-VP hardware output graph and VoiceProcessingIO hardware AEC"
        )
    }

    // MARK: - Playback & Barge-In Controls

    /// Enqueues 24 kHz mono PCM16 assistant audio for full-duplex playback.
    public func enqueueOutputPCM16(_ pcm16Data: Data) {
        playbackQueue.enqueue(pcm16Data)
    }

    /// Immediately clears all pending playback chunks and stops the player node for zero-tail Barge-In.
    public func flushPlayback() {
        playbackQueue.flush()
    }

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

    public func diagnostics() -> AudioPipelineDiagnostics {
        lock.lock()
        let snap = AudioPipelineDiagnostics(
            isRunning: isRunning,
            isPlaybackOnly: isPlaybackOnly,
            isMuted: isMuted,
            routeDecision: currentRouteDecision,
            voiceProcessingActive: voiceProcessingActive,
            separatePlaybackEngineActive: separatePlaybackEngineActive,
            configChangeRecoveryCount: configChangeRecoveryCount,
            playbackSnapshot: playbackQueue.snapshot()
        )
        lock.unlock()
        return snap
    }

    /// Hardware-independent self-check helper validating route selection, PCM16->Float32 conversion, and instant `flush()`.
    public static func runSelfCheck(
        inputTransport: AudioTransportKind,
        outputTransport: AudioTransportKind,
        sampleChunks: [Data]
    ) -> AudioSelfCheckReport {
        let decision = resolveRoute(inputTransport: inputTransport, outputTransport: outputTransport)
        let queue = PCMPlaybackQueue()
        for chunk in sampleChunks {
            queue.enqueue(chunk)
        }
        let pendingBefore = queue.pendingChunkCount
        var convertedFrames = 0
        if let dequeued = queue.dequeueNextBuffer() {
            convertedFrames = Int(dequeued.buffer.frameLength)
        }
        queue.flush()
        let after = queue.snapshot()
        let expectedRouteValid = (inputTransport.isBluetooth || outputTransport.isBluetooth)
            ? (decision.topology == .dualEngineBluetoothSplit && !decision.voiceProcessingEnabled && decision.deferredPlaybackDelayMs > 0)
            : (decision.topology == .singleEngineHardwareAEC && decision.voiceProcessingEnabled && decision.preconnectOutputBeforeVP)
        let passed = expectedRouteValid
            && after.pendingChunkCount == 0
            && after.inFlightChunkCount == 0
            && (sampleChunks.isEmpty || convertedFrames > 0)

        return AudioSelfCheckReport(
            routeDecision: decision,
            enqueuedChunks: sampleChunks.count,
            convertedSampleFrames: convertedFrames,
            pendingBeforeFlush: pendingBefore,
            pendingAfterFlush: after.pendingChunkCount,
            inFlightAfterFlush: after.inFlightChunkCount,
            passed: passed
        )
    }

    // MARK: - Full-Duplex Lifecycle

    private func performOnEngineQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.engineQueueKey) != nil {
            return try body()
        }
        return try engineQueue.sync(execute: body)
    }

    public func start() throws {
        try performOnEngineQueue {
            try startFullDuplexLocked(resetPlaybackQueue: false)
        }
    }

    /// Starts output-only playback (without opening the microphone), useful when receiving audio replies in text mode.
    public func startPlaybackOnly() throws {
        try performOnEngineQueue {
            lock.lock()
            let alreadyCapture = isRunning
            let alreadyPlaybackOnly = isPlaybackOnly
            lock.unlock()
            if alreadyCapture || alreadyPlaybackOnly { return }

            let transports = transportProvider()
            let decision = Self.resolveRoute(inputTransport: transports.input, outputTransport: transports.output)
            let epoch = advanceEpochLocked()
            try startDedicatedPlaybackEngineLocked(epoch: epoch, route: decision, markPlaybackOnly: true)
        }
    }

    public func stop() {
        performOnEngineQueue {
            teardownEnginesLocked(flushPlaybackQueue: true)
        }
        onAudioLevel?(0, 0)
    }

    // MARK: - Engine Setup (engineQueue-isolated)

    private func advanceEpochLocked() -> UInt64 {
        lock.lock()
        engineEpoch &+= 1
        let epoch = engineEpoch
        lock.unlock()
        return epoch
    }

    private func startFullDuplexLocked(resetPlaybackQueue: Bool) throws {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        lock.unlock()

        // If playback-only was running, tear it down cleanly before establishing full duplex.
        teardownEnginesLocked(flushPlaybackQueue: resetPlaybackQueue)

        let transports = transportProvider()
        let decision = Self.resolveRoute(inputTransport: transports.input, outputTransport: transports.output)
        let epoch = advanceEpochLocked()

        lock.lock()
        isRunning = true
        isPlaybackOnly = false
        currentRouteDecision = decision
        voiceProcessingActive = false
        separatePlaybackEngineActive = false
        pendingPCM.removeAll(keepingCapacity: true)
        lock.unlock()

        do {
            switch decision.topology {
            case .singleEngineHardwareAEC:
                try startSingleEngineHardwareAECLocked(epoch: epoch, route: decision)
            case .dualEngineBluetoothSplit:
                try startDualEngineBluetoothSplitLocked(epoch: epoch, route: decision)
            }
        } catch {
            teardownEnginesLocked(flushPlaybackQueue: false)
            throw error
        }
    }

    /// OpenDive `-10875` avoidance pattern:
    /// 1. Read real hardware output format BEFORE touching `setVoiceProcessingEnabled(true)`.
    /// 2. Attach `AVAudioPlayerNode` and explicitly connect `playerNode -> mainMixerNode -> outputNode`.
    /// 3. Enable Apple `VoiceProcessingIO` hardware AEC on `inputNode` (degrading safely on virtual devices).
    /// 4. Read post-VP input format, install capture tap, prepare & start single engine.
    private func startSingleEngineHardwareAECLocked(epoch: UInt64, route: AudioRouteDecision) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        // Step 1 & 2: Pre-connect output graph using actual hardware output format BEFORE enabling VP.
        let hwOutputFormat = engine.outputNode.outputFormat(forBus: 0)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackQueue.playbackFormat)
        let outputConnectionFormat = (hwOutputFormat.sampleRate > 0 && hwOutputFormat.channelCount > 0) ? hwOutputFormat : nil
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputConnectionFormat)

        // Step 3: Enable hardware AEC via VoiceProcessingIO.
        var vpEnabled = false
        if route.voiceProcessingEnabled {
            do {
                try engine.inputNode.setVoiceProcessingEnabled(true)
                vpEnabled = true
            } catch {
                // Virtual/aggregate devices may reject VoiceProcessingIO; keep full-duplex audio running without crashing.
                vpEnabled = false
            }
        }

        // Step 4: Install capture tap using post-VP input node format.
        try installCaptureTap(on: engine)
        engine.prepare()
        try engine.start()

        let adapter = AVAudioPlayerNodeAdapter(node: player)
        adapter.play()

        lock.lock()
        captureEngine = engine
        playbackEngine = nil
        playerNode = player
        voiceProcessingActive = vpEnabled
        separatePlaybackEngineActive = false
        lock.unlock()

        observeConfigurationChange(for: engine, epoch: epoch)
        playbackQueue.attach(scheduler: adapter)
    }

    /// Doppio Bluetooth HFP/A2DP pattern:
    /// 1. Start capture engine WITHOUT VoiceProcessingIO so Bluetooth HFP profile negotiation stays stable.
    /// 2. After `deferredPlaybackDelayMs`, spin up a separate `AVAudioEngine` dedicated to `AVAudioPlayerNode`.
    private func startDualEngineBluetoothSplitLocked(epoch: UInt64, route: AudioRouteDecision) throws {
        let capture = AVAudioEngine()
        // Explicitly keep VoiceProcessingIO disabled on Bluetooth routes to avoid HFP audio corruption / crash.
        try installCaptureTap(on: capture)
        capture.prepare()
        try capture.start()

        lock.lock()
        captureEngine = capture
        playbackEngine = nil
        playerNode = nil
        voiceProcessingActive = false
        separatePlaybackEngineActive = false
        lock.unlock()

        observeConfigurationChange(for: capture, epoch: epoch)

        let delayMs = max(0, route.deferredPlaybackDelayMs)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let valid = self.isRunning && self.engineEpoch == epoch
            self.lock.unlock()
            guard valid else { return }
            try? self.startDedicatedPlaybackEngineLocked(epoch: epoch, route: route, markPlaybackOnly: false)
        }
        deferredPlaybackWorkItem?.cancel()
        deferredPlaybackWorkItem = work
        if delayMs == 0 {
            engineQueue.async(execute: work)
        } else {
            engineQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    private func startDedicatedPlaybackEngineLocked(
        epoch: UInt64,
        route: AudioRouteDecision,
        markPlaybackOnly: Bool
    ) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        let hwOutputFormat = engine.outputNode.outputFormat(forBus: 0)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackQueue.playbackFormat)
        let outputConnectionFormat = (hwOutputFormat.sampleRate > 0 && hwOutputFormat.channelCount > 0) ? hwOutputFormat : nil
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputConnectionFormat)

        engine.prepare()
        try engine.start()

        let adapter = AVAudioPlayerNodeAdapter(node: player)
        adapter.play()

        lock.lock()
        if epoch != engineEpoch {
            lock.unlock()
            player.stop()
            engine.stop()
            return
        }
        playbackEngine = engine
        playerNode = player
        separatePlaybackEngineActive = true
        currentRouteDecision = route
        if markPlaybackOnly {
            isPlaybackOnly = true
        }
        lock.unlock()

        observeConfigurationChange(for: engine, epoch: epoch)
        playbackQueue.attach(scheduler: adapter)
    }

    private func installCaptureTap(on engine: AVAudioEngine) throws {
        let inputNode = engine.inputNode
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

        let tapFrames = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.035)))
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, converter: converter, targetFormat: targetFormat)
        }
    }

    private func observeConfigurationChange(for engine: AVAudioEngine, epoch: UInt64) {
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleConfigurationRecovery(forEpoch: epoch)
        }
        lock.lock()
        configObservers.append(token)
        lock.unlock()
    }

    private func scheduleConfigurationRecovery(forEpoch epoch: UInt64) {
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.recoveryWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let activeFullDuplex = self.isRunning
                let activePlaybackOnly = self.isPlaybackOnly
                let sameEpoch = (self.engineEpoch == epoch)
                if sameEpoch && (activeFullDuplex || activePlaybackOnly) {
                    self.configChangeRecoveryCount += 1
                }
                self.lock.unlock()
                guard sameEpoch else { return }

                if activeFullDuplex {
                    self.teardownEnginesLocked(flushPlaybackQueue: false)
                    try? self.startFullDuplexLocked(resetPlaybackQueue: false)
                } else if activePlaybackOnly {
                    self.teardownEnginesLocked(flushPlaybackQueue: false)
                    let transports = self.transportProvider()
                    let decision = Self.resolveRoute(inputTransport: transports.input, outputTransport: transports.output)
                    let nextEpoch = self.advanceEpochLocked()
                    try? self.startDedicatedPlaybackEngineLocked(
                        epoch: nextEpoch,
                        route: decision,
                        markPlaybackOnly: true
                    )
                }
            }
            self.recoveryWorkItem = work
            self.engineQueue.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
        }
    }

    private func teardownEnginesLocked(flushPlaybackQueue: Bool) {
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        deferredPlaybackWorkItem?.cancel()
        deferredPlaybackWorkItem = nil

        lock.lock()
        engineEpoch &+= 1
        let observers = configObservers
        configObservers.removeAll()
        let oldCapture = captureEngine
        let oldPlayback = playbackEngine
        let oldPlayer = playerNode
        captureEngine = nil
        playbackEngine = nil
        playerNode = nil
        isRunning = false
        isPlaybackOnly = false
        voiceProcessingActive = false
        separatePlaybackEngineActive = false
        pendingPCM.removeAll(keepingCapacity: false)
        lock.unlock()

        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }

        playbackQueue.attach(scheduler: nil)
        if flushPlaybackQueue {
            playbackQueue.flush()
        }

        oldPlayer?.stop()
        if let oldCapture {
            oldCapture.inputNode.removeTap(onBus: 0)
            oldCapture.stop()
        }
        oldPlayback?.stop()
    }

    // MARK: - Capture Metering & Resampling

    private func processInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        let (rms, peak) = computeMeter(buffer)

        lock.lock()
        let muted = isMuted
        if muted {
            smoothedLevel = 0
        } else {
            let compressed = min(1.0, powf(rms * 5.6, 0.70))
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
