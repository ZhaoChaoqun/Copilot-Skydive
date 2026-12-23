import Foundation

// MARK: - Models

/// Standalone Azure Voice Live v1 Realtime transcription models (`intent=transcription`).
/// Model selection is always sent inside `session.update`, never in the WebSocket URL query string.
public enum AzureTranscriptionModel: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case maiTranscribe2Streaming = "mai-transcribe-2-streaming"
    case maiTranscribe25Streaming = "mai-transcribe-2.5-streaming"
    case maiTranscribe2 = "mai-transcribe-2"
    case azureSpeech = "azure-speech"
    case azureSpeechStreaming = "azure-speech-streaming"
    case gpt4oTranscribe = "gpt-4o-transcribe"

    public static let `default`: AzureTranscriptionModel = .maiTranscribe2Streaming

    /// Whether this model emits streaming replaceable `intermediate` / `delta` hypotheses.
    public var supportsStreamingPartials: Bool {
        switch self {
        case .maiTranscribe2Streaming, .maiTranscribe25Streaming, .azureSpeechStreaming:
            return true
        case .maiTranscribe2, .azureSpeech, .gpt4oTranscribe:
            return false
        }
    }

    /// Whether this model uses client-committed turns (`turn_detection: null`) by default in GA v1.
    public var prefersClientCommit: Bool {
        switch self {
        case .maiTranscribe2Streaming, .maiTranscribe25Streaming, .maiTranscribe2:
            return true
        case .azureSpeech, .azureSpeechStreaming, .gpt4oTranscribe:
            return false
        }
    }
}

// MARK: - Turn Detection

/// Turn detection strategy for standalone Azure Voice Live v1 transcription sessions.
public enum AzureTurnDetectionMode: Sendable, Equatable {
    /// Pure-Swift client-side energy VAD (`turn_detection: null` in `session.update`).
    /// Automatically detects speech boundaries and sends `input_audio_buffer.commit` on utterance end.
    case clientEnergyVAD

    /// Server-side VAD configured in `session.audio.input.turn_detection`
    /// (relies on `input_audio_buffer.speech_started` / `input_audio_buffer.speech_stopped`).
    case serverVAD(type: String, silenceDurationMs: Int)

    /// Manual turn control (`turn_detection: null` in `session.update`);
    /// caller explicitly invokes `commitAudioBuffer()`.
    case manualCommit

    public var serverVADEnabled: Bool {
        if case .serverVAD = self { return true }
        return false
    }
}

// MARK: - ClientEnergyVAD

/// Pure-Swift, zero-dependency energy-based Voice Activity Detector for 24 kHz mono PCM16 frames.
/// Uses sample counts (rather than wall-clock time) so timing is 100% deterministic in unit tests.
public struct ClientEnergyVAD: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Audio sample rate in Hz (default 24000 for Voice Live PCM16).
        public var sampleRate: Int

        /// Speech start threshold as either normalized RMS amplitude in `(0, 1]`
        /// (e.g. `0.018` ~= `-34.9 dBFS`) or negative dBFS (e.g. `-35.0`).
        public var speechStartThreshold: Double

        /// Optional lower threshold for continuing active speech (hysteresis).
        /// Accepts either normalized RMS in `(0, 1]` or negative dBFS. Defaults to `speechStartThreshold`.
        public var speechStopThreshold: Double?

        /// Consecutive trailing silence duration (ms) required to end an utterance and commit.
        public var silenceDurationMs: Int

        /// Minimum accumulated speech duration (ms) required to emit a commit.
        /// Brief bursts shorter than this threshold are discarded with `shouldClearBuffer`.
        public var minSpeechMs: Int

        /// Hard cap on a single turn's total duration (seconds) before forcing a commit.
        public var maxTurnSeconds: Double

        /// Number of idle silence chunks retained as pre-roll and flushed ahead of speech onset.
        public var preRollChunks: Int

        /// Number of consecutive qualified active frames required before declaring `didStartSpeech`
        /// (default `2` = 80 ms at 40 ms/chunk, rejecting single-frame keyboard spikes).
        public var minOnsetFrames: Int

        /// Maximum crest factor (`peak / rms`) allowed for a frame to qualify as speech onset.
        /// Crisp transient keyboard clicks (`> 4.5`) are rejected without clipping normal speech.
        /// Set `<= 0` to disable crest-factor impulse suppression.
        public var maxOnsetCrestFactor: Double

        /// Multiplier applied to the slowly-tracked ambient noise floor RMS (`max(startRMS, noiseFloor * multiplier)`).
        /// Set `<= 0` to disable dynamic noise-floor elevation.
        public var noiseFloorMultiplier: Double

        /// Trailing silence duration (ms) before the first Smart-Turn acoustic end-of-turn probe.
        public var smartTurnProbeSilenceMs: Int

        /// Re-probe interval (ms) while trailing silence continues after an incomplete prediction.
        public var smartTurnRecheckIntervalMs: Int

        /// Smart-Turn end-of-turn probability threshold in `[0, 1]` (commit when `>= threshold`).
        public var smartTurnThreshold: Double

        /// Hard silence cap (ms) forcing a commit when Smart-Turn keeps predicting incomplete.
        public var smartTurnMaxSilenceMs: Int

        /// Speech start probability threshold in `[0, 1]` when a neural `SpeechActivityDetector` (Silero VAD) is active.
        public var sileroStartThreshold: Float

        /// Speech continuation probability threshold in `[0, 1]` (hysteresis) when Silero VAD is active.
        public var sileroStopThreshold: Float

        /// Minimum accumulated speech duration (ms) required to commit when a neural speech detector is active.
        /// Default `80` ms allows crisp single-syllable commands ("上/下/左/右", ~100–200 ms) to commit reliably
        /// while neural classification filters out keyboard/mouse clicks.
        public var neuralMinSpeechMs: Int

        /// Consecutive positive neural frames required before declaring `didStartSpeech` (default `1` = 32–40 ms).
        public var neuralMinOnsetFrames: Int

        /// Default cheap linear RMS pre-gate threshold applied before invoking CoreML Silero VAD
        /// while `!isSpeaking` and no onset streak is active. Near-zero room silence (`rms < 0.004`,
        /// ~= `-48 dBFS`) safely bypasses CoreML inference without delaying normal speech onset.
        public static let defaultSileroRMSPreGateThreshold: Double = 0.004

        /// Normalized linear RMS pre-gate threshold in `[0, 1]` before running CoreML Silero VAD while idle.
        /// Set `<= 0` to disable pre-gating and evaluate Silero unconditionally on every frame.
        public var sileroRMSPreGateThreshold: Double

        public static let `default` = Configuration()

        public init(
            sampleRate: Int = 24_000,
            speechStartThreshold: Double = 0.018,
            speechStopThreshold: Double? = 0.010,
            silenceDurationMs: Int = 600,
            minSpeechMs: Int = 120,
            maxTurnSeconds: Double = 30.0,
            preRollChunks: Int = 5,
            minOnsetFrames: Int = 2,
            maxOnsetCrestFactor: Double = 4.5,
            noiseFloorMultiplier: Double = 2.5,
            smartTurnProbeSilenceMs: Int = 340,
            smartTurnRecheckIntervalMs: Int = 150,
            smartTurnThreshold: Double = 0.50,
            smartTurnMaxSilenceMs: Int = 1200,
            sileroStartThreshold: Float = 0.50,
            sileroStopThreshold: Float = 0.35,
            neuralMinSpeechMs: Int = 80,
            neuralMinOnsetFrames: Int = 1,
            sileroRMSPreGateThreshold: Double = Configuration.defaultSileroRMSPreGateThreshold
        ) {
            self.sampleRate = max(1, sampleRate)
            self.speechStartThreshold = speechStartThreshold
            self.speechStopThreshold = speechStopThreshold
            self.silenceDurationMs = max(0, silenceDurationMs)
            self.minSpeechMs = max(0, minSpeechMs)
            self.maxTurnSeconds = max(0.1, maxTurnSeconds)
            self.preRollChunks = max(0, preRollChunks)
            self.minOnsetFrames = max(1, minOnsetFrames)
            self.maxOnsetCrestFactor = max(0.0, maxOnsetCrestFactor)
            self.noiseFloorMultiplier = max(0.0, noiseFloorMultiplier)
            let resolvedProbeSilenceMs = max(0, smartTurnProbeSilenceMs)
            self.smartTurnProbeSilenceMs = resolvedProbeSilenceMs
            self.smartTurnRecheckIntervalMs = max(1, smartTurnRecheckIntervalMs)
            self.smartTurnThreshold = min(1.0, max(0.0, smartTurnThreshold))
            self.smartTurnMaxSilenceMs = max(resolvedProbeSilenceMs, smartTurnMaxSilenceMs)
            let clampedStart = min(1.0, max(0.0, sileroStartThreshold))
            self.sileroStartThreshold = clampedStart
            self.sileroStopThreshold = min(clampedStart, max(0.0, sileroStopThreshold))
            self.neuralMinSpeechMs = max(0, neuralMinSpeechMs)
            self.neuralMinOnsetFrames = max(1, neuralMinOnsetFrames)
            self.sileroRMSPreGateThreshold = sileroRMSPreGateThreshold.isFinite
                ? min(1.0, max(0.0, sileroRMSPreGateThreshold))
                : 0.0
        }

        /// Normalized linear RMS start threshold in `[0, 1]`.
        public var effectiveStartRMS: Double {
            Self.resolveRMSThreshold(speechStartThreshold)
        }

        /// Normalized linear RMS continuation threshold in `[0, 1]`, clamped to never exceed `effectiveStartRMS`.
        public var effectiveStopRMS: Double {
            min(effectiveStartRMS, Self.resolveRMSThreshold(speechStopThreshold ?? speechStartThreshold))
        }

        private static func resolveRMSThreshold(_ value: Double) -> Double {
            if value < 0 {
                return ClientEnergyVAD.dBFSToNormalizedRMS(value)
            }
            return min(1.0, max(0.0, value))
        }
    }

    public struct SmartTurnProbeResult: Sendable, Equatable {
        public let probability: Double?
        public let inferenceMs: Double
        public let trailingSilenceMs: Double
        public let decision: String

        public init(
            probability: Double?,
            inferenceMs: Double,
            trailingSilenceMs: Double,
            decision: String
        ) {
            self.probability = probability
            self.inferenceMs = inferenceMs
            self.trailingSilenceMs = trailingSilenceMs
            self.decision = decision
        }
    }

    public struct Decision: Sendable, Equatable {
        public let rms: Double
        public let dBFS: Double
        public let crestFactor: Double
        public let isSpeechFrame: Bool
        public let isSpeaking: Bool
        public let didStartSpeech: Bool
        public let didEndSpeech: Bool
        public let shouldCommit: Bool
        public let shouldClearBuffer: Bool
        public let chunksToSend: [Data]
        public let smartTurnProbe: SmartTurnProbeResult?
        /// Actual measured speech endpointing latency in ms when `didEndSpeech == true`
        /// (trailing silence + CoreML Smart-Turn inference time, or accumulated VAD silence).
        public let endpointLatencyMs: Double?
        /// Neural speech probability in `[0, 1]` when a `SpeechActivityDetector` (Silero VAD) evaluated this frame.
        public let speechProbability: Float?
        /// Accumulated speech duration (ms) that was discarded when `shouldClearBuffer == true`.
        public let discardedSpeechMs: Double?
        /// Effective minimum speech duration threshold (ms) applied when discarding a short burst.
        public let minSpeechThresholdMs: Int?

        public init(
            rms: Double,
            dBFS: Double,
            crestFactor: Double = 0.0,
            isSpeechFrame: Bool,
            isSpeaking: Bool,
            didStartSpeech: Bool,
            didEndSpeech: Bool,
            shouldCommit: Bool,
            shouldClearBuffer: Bool,
            chunksToSend: [Data],
            smartTurnProbe: SmartTurnProbeResult? = nil,
            endpointLatencyMs: Double? = nil,
            speechProbability: Float? = nil,
            discardedSpeechMs: Double? = nil,
            minSpeechThresholdMs: Int? = nil
        ) {
            self.rms = rms
            self.dBFS = dBFS
            self.crestFactor = crestFactor
            self.isSpeechFrame = isSpeechFrame
            self.isSpeaking = isSpeaking
            self.didStartSpeech = didStartSpeech
            self.didEndSpeech = didEndSpeech
            self.shouldCommit = shouldCommit
            self.shouldClearBuffer = shouldClearBuffer
            self.chunksToSend = chunksToSend
            self.smartTurnProbe = smartTurnProbe
            self.endpointLatencyMs = endpointLatencyMs
            self.speechProbability = speechProbability
            self.discardedSpeechMs = discardedSpeechMs
            self.minSpeechThresholdMs = minSpeechThresholdMs
        }
    }

    public let configuration: Configuration
    public let predictor: (any AcousticTurnPredictor)?
    public let speechDetector: (any SpeechActivityDetector)?
    public private(set) var isSpeaking = false
    public private(set) var speechDurationMs: Double = 0
    public private(set) var trailingSilenceMs: Double = 0
    public private(set) var turnDurationMs: Double = 0
    public private(set) var noiseFloorRMS: Double = 0
    /// Number of idle silent frames that safely bypassed CoreML `speechDetector.evaluate` via the cheap RMS pre-gate.
    public private(set) var neuralPreGateBypassCount: Int = 0
    /// Tracks whether `speechDetector` has accumulated streaming audio / LSTM state since its last `reset()`.
    private var neuralDetectorDirty: Bool = false
    private var preRollBuffer: [Data] = []
    private var pendingOnsetChunks: [Data] = []
    private var pendingOnsetDurationMs: Double = 0
    private var turnAudioBuffer: TurnAudioRingBuffer
    private var nextSmartTurnProbeSilenceMs: Double?

    public var preRollCount: Int { preRollBuffer.count }
    public var pendingOnsetCount: Int { pendingOnsetChunks.count }
    public var turnBufferedSampleCount: Int { turnAudioBuffer.sampleCount }

    /// Minimum accumulated speech duration (ms) applied to commit vs. clear decisions.
    public var effectiveMinSpeechMs: Int {
        speechDetector != nil ? configuration.neuralMinSpeechMs : configuration.minSpeechMs
    }

    /// Consecutive speech frames required to declare onset.
    public var effectiveMinOnsetFrames: Int {
        speechDetector != nil ? configuration.neuralMinOnsetFrames : configuration.minOnsetFrames
    }

    /// Current effective onset RMS threshold factoring in the slowly tracked ambient noise floor.
    public var effectiveOnsetThreshold: Double {
        let staticThreshold = configuration.effectiveStartRMS
        guard configuration.noiseFloorMultiplier > 0 else { return staticThreshold }
        return max(staticThreshold, noiseFloorRMS * configuration.noiseFloorMultiplier)
    }

    public init(
        configuration: Configuration = .default,
        predictor: (any AcousticTurnPredictor)? = nil,
        speechDetector: (any SpeechActivityDetector)? = nil
    ) {
        self.configuration = configuration
        self.predictor = predictor
        self.speechDetector = speechDetector
        self.turnAudioBuffer = TurnAudioRingBuffer(capacity: SmartTurnAudioResampler.maxInputSamples24k)
    }

    /// Converts dBFS (e.g. `-35.0`) to normalized RMS amplitude in `(0, 1]`.
    public static func dBFSToNormalizedRMS(_ dBFS: Double) -> Double {
        if dBFS >= 0 { return 1.0 }
        return pow(10.0, dBFS / 20.0)
    }

    /// Converts normalized RMS amplitude in `[0, 1]` to dBFS (floored at `-120.0`).
    public static func normalizedRMSToDBFS(_ rms: Double) -> Double {
        guard rms > 0 else { return -120.0 }
        return max(-120.0, 20.0 * log10(rms))
    }

    /// Computes normalized RMS, peak amplitude, crest factor (`peak / rms`), and dBFS for little-endian mono PCM16 data.
    public static func computeEnergyMetrics(
        pcm16Data: Data
    ) -> (rms: Double, peak: Double, crestFactor: Double, dBFS: Double) {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return (0.0, 0.0, 0.0, -120.0) }

        var sumSquares: Double = 0.0
        var maxAbs: Double = 0.0
        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<sampleCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                let normalized = Double(sample) / 32768.0
                let absVal = abs(normalized)
                if absVal > maxAbs {
                    maxAbs = absVal
                }
                sumSquares += normalized * normalized
            }
        }

        let rms = sqrt(sumSquares / Double(sampleCount))
        let crestFactor = rms > 1e-9 ? (maxAbs / rms) : 0.0
        return (rms, maxAbs, crestFactor, normalizedRMSToDBFS(rms))
    }

    /// Computes normalized RMS amplitude in `[0, 1]` and dBFS for little-endian mono PCM16 data.
    public static func computeEnergy(pcm16Data: Data) -> (rms: Double, dBFS: Double) {
        let metrics = computeEnergyMetrics(pcm16Data: pcm16Data)
        return (metrics.rms, metrics.dBFS)
    }

    /// Pure pre-gate decision determining whether a 40ms PCM chunk should invoke CoreML `SpeechActivityDetector.evaluate`.
    /// - Always returns `true` when already speaking (`isSpeaking == true`) or inside an active onset streak
    ///   (`hasPendingOnset == true`) so quiet inter-word pauses and trailing-silence endpointing behave identically.
    /// - When idle (`!isSpeaking && !hasPendingOnset`), skips CoreML inference when `rms < preGateThreshold`.
    public static func shouldRunNeuralSpeechDetector(
        rms: Double,
        isSpeaking: Bool,
        hasPendingOnset: Bool = false,
        preGateThreshold: Double = Configuration.defaultSileroRMSPreGateThreshold
    ) -> Bool {
        if isSpeaking || hasPendingOnset {
            return true
        }
        guard preGateThreshold > 0.0 else {
            return true
        }
        return rms >= preGateThreshold
    }

    /// Processes one PCM16 chunk and returns VAD state transitions, audio chunks to stream,
    /// and whether the client should commit or clear the server's input audio buffer.
    public mutating func process(_ pcmData: Data) -> Decision {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else {
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: isSpeaking,
                didStartSpeech: false,
                didEndSpeech: false,
                shouldCommit: false,
                shouldClearBuffer: false,
                chunksToSend: []
            )
        }

        let (rms, _, crestFactor, dBFS) = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let chunkDurationMs = (Double(sampleCount) / Double(configuration.sampleRate)) * 1000.0
        let neuralEval: SpeechActivityEvaluation?
        let bypassedByRMSPreGate: Bool
        if let speechDetector {
            if Self.shouldRunNeuralSpeechDetector(
                rms: rms,
                isSpeaking: isSpeaking,
                hasPendingOnset: !pendingOnsetChunks.isEmpty,
                preGateThreshold: configuration.sileroRMSPreGateThreshold
            ) {
                neuralDetectorDirty = true
                neuralEval = speechDetector.evaluate(
                    pcm24kMono: pcmData,
                    startThreshold: configuration.sileroStartThreshold,
                    stopThreshold: configuration.sileroStopThreshold,
                    isCurrentlySpeaking: isSpeaking
                )
                bypassedByRMSPreGate = false
            } else {
                resetNeuralDetectorIfDirty()
                neuralEval = nil
                bypassedByRMSPreGate = true
                neuralPreGateBypassCount += 1
            }
        } else {
            neuralEval = nil
            bypassedByRMSPreGate = false
        }
        let speechProbability: Float? = bypassedByRMSPreGate ? 0.0 : neuralEval?.probability
        let activeMinSpeechMs = (neuralEval != nil || bypassedByRMSPreGate) ? configuration.neuralMinSpeechMs : configuration.minSpeechMs
        let activeMinOnsetFrames = (neuralEval != nil || bypassedByRMSPreGate) ? configuration.neuralMinOnsetFrames : configuration.minOnsetFrames

        var didStartSpeech = false
        var didEndSpeech = false
        var shouldCommit = false
        var shouldClearBuffer = false
        var discardedSpeechMs: Double? = nil
        var minSpeechThresholdMs: Int? = nil
        var chunksToSend: [Data] = []
        var smartTurnProbe: SmartTurnProbeResult? = nil
        let isSpeechFrame: Bool

        if !isSpeaking {
            let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || crestFactor <= configuration.maxOnsetCrestFactor
            let isQualifiedOnsetFrame: Bool
            if bypassedByRMSPreGate {
                isQualifiedOnsetFrame = false
            } else if let neuralEval {
                isQualifiedOnsetFrame = neuralEval.isSpeech
            } else {
                let onsetThreshold = effectiveOnsetThreshold
                let passesEnergy = rms >= onsetThreshold && rms > 0.0
                isQualifiedOnsetFrame = passesEnergy && passesCrest
            }
            isSpeechFrame = isQualifiedOnsetFrame

            if isQualifiedOnsetFrame {
                pendingOnsetChunks.append(pcmData)
                pendingOnsetDurationMs += chunkDurationMs

                if pendingOnsetChunks.count < activeMinOnsetFrames {
                    return Decision(
                        rms: rms,
                        dBFS: dBFS,
                        crestFactor: crestFactor,
                        isSpeechFrame: true,
                        isSpeaking: false,
                        didStartSpeech: false,
                        didEndSpeech: false,
                        shouldCommit: false,
                        shouldClearBuffer: false,
                        chunksToSend: [],
                        speechProbability: speechProbability
                    )
                }

                isSpeaking = true
                didStartSpeech = true
                speechDurationMs = pendingOnsetDurationMs
                trailingSilenceMs = 0
                turnDurationMs = pendingOnsetDurationMs
                nextSmartTurnProbeSilenceMs = Double(configuration.smartTurnProbeSilenceMs)

                chunksToSend.reserveCapacity(preRollBuffer.count + pendingOnsetChunks.count)
                chunksToSend.append(contentsOf: preRollBuffer)
                chunksToSend.append(contentsOf: pendingOnsetChunks)
                if predictor != nil {
                    turnAudioBuffer.reset()
                    for preRollChunk in preRollBuffer {
                        turnAudioBuffer.append(pcm16Data: preRollChunk)
                    }
                    for onsetChunk in pendingOnsetChunks {
                        turnAudioBuffer.append(pcm16Data: onsetChunk)
                    }
                }
                preRollBuffer.removeAll(keepingCapacity: true)
                pendingOnsetChunks.removeAll(keepingCapacity: true)
                pendingOnsetDurationMs = 0
            } else {
                // Transient impulse or sub-threshold frame: discard any tentative onset frames
                // back into pre-roll so single-frame keyboard clicks never trigger `didStartSpeech`.
                if !pendingOnsetChunks.isEmpty {
                    for pending in pendingOnsetChunks {
                        appendPreRoll(pending)
                    }
                    pendingOnsetChunks.removeAll(keepingCapacity: true)
                    pendingOnsetDurationMs = 0
                }
                appendPreRoll(pcmData)
                if passesCrest {
                    updateNoiseFloor(with: rms)
                }
                return Decision(
                    rms: rms,
                    dBFS: dBFS,
                    crestFactor: crestFactor,
                    isSpeechFrame: false,
                    isSpeaking: false,
                    didStartSpeech: false,
                    didEndSpeech: false,
                    shouldCommit: false,
                    shouldClearBuffer: false,
                    chunksToSend: [],
                    speechProbability: speechProbability
                )
            }
        } else {
            if let neuralEval {
                isSpeechFrame = neuralEval.isSpeech
            } else {
                isSpeechFrame = rms >= configuration.effectiveStopRMS && rms > 0.0
            }
            turnDurationMs += chunkDurationMs
            if isSpeechFrame {
                speechDurationMs += chunkDurationMs
                trailingSilenceMs = 0
                nextSmartTurnProbeSilenceMs = Double(configuration.smartTurnProbeSilenceMs)
            } else {
                trailingSilenceMs += chunkDurationMs
            }
            chunksToSend.append(pcmData)
            if predictor != nil {
                turnAudioBuffer.append(pcm16Data: pcmData)
            }
        }

        let epsilon = 1e-6
        let maxTurnMs = configuration.maxTurnSeconds * 1000.0
        let hitMaxTurnLimit = turnDurationMs + epsilon >= maxTurnMs
        var measuredEndpointLatencyMs: Double? = nil

        if let predictor {
            if hitMaxTurnLimit {
                didEndSpeech = true
                measuredEndpointLatencyMs = trailingSilenceMs
                if speechDurationMs >= Double(activeMinSpeechMs) {
                    shouldCommit = true
                } else {
                    shouldClearBuffer = true
                    discardedSpeechMs = speechDurationMs
                    minSpeechThresholdMs = activeMinSpeechMs
                    if !isSpeechFrame {
                        chunksToSend.removeAll()
                    }
                }
                resetActiveTurnState()
            } else if !isSpeechFrame {
                if speechDurationMs < Double(activeMinSpeechMs) {
                    if trailingSilenceMs + epsilon >= Double(configuration.silenceDurationMs) {
                        didEndSpeech = true
                        measuredEndpointLatencyMs = trailingSilenceMs
                        shouldClearBuffer = true
                        discardedSpeechMs = speechDurationMs
                        minSpeechThresholdMs = activeMinSpeechMs
                        chunksToSend.removeAll()
                        resetActiveTurnState()
                    }
                } else if trailingSilenceMs + epsilon >= Double(configuration.smartTurnMaxSilenceMs) {
                    didEndSpeech = true
                    shouldCommit = true
                    measuredEndpointLatencyMs = trailingSilenceMs
                    smartTurnProbe = SmartTurnProbeResult(
                        probability: nil,
                        inferenceMs: 0.0,
                        trailingSilenceMs: trailingSilenceMs,
                        decision: "max_silence_commit"
                    )
                    resetActiveTurnState()
                } else {
                    let probeTargetMs = nextSmartTurnProbeSilenceMs ?? Double(configuration.smartTurnProbeSilenceMs)
                    if trailingSilenceMs + epsilon >= probeTargetMs {
                        let turnAudio = turnAudioBuffer.snapshot()
                        if let prediction = predictor.predictEndOfTurnWithTiming(pcm24kMono: turnAudio) {
                            if prediction.probability >= configuration.smartTurnThreshold {
                                didEndSpeech = true
                                shouldCommit = true
                                measuredEndpointLatencyMs = trailingSilenceMs + prediction.inferenceMs
                                smartTurnProbe = SmartTurnProbeResult(
                                    probability: prediction.probability,
                                    inferenceMs: prediction.inferenceMs,
                                    trailingSilenceMs: trailingSilenceMs,
                                    decision: "commit"
                                )
                                resetActiveTurnState()
                            } else {
                                smartTurnProbe = SmartTurnProbeResult(
                                    probability: prediction.probability,
                                    inferenceMs: prediction.inferenceMs,
                                    trailingSilenceMs: trailingSilenceMs,
                                    decision: "hold"
                                )
                                nextSmartTurnProbeSilenceMs = trailingSilenceMs + Double(configuration.smartTurnRecheckIntervalMs)
                            }
                        } else {
                            let hitFallbackSilence = trailingSilenceMs + epsilon >= Double(configuration.silenceDurationMs)
                            smartTurnProbe = SmartTurnProbeResult(
                                probability: nil,
                                inferenceMs: 0.0,
                                trailingSilenceMs: trailingSilenceMs,
                                decision: hitFallbackSilence ? "fallback_commit" : "fallback_hold"
                            )
                            if hitFallbackSilence {
                                didEndSpeech = true
                                shouldCommit = true
                                measuredEndpointLatencyMs = trailingSilenceMs
                                resetActiveTurnState()
                            } else {
                                nextSmartTurnProbeSilenceMs = trailingSilenceMs + Double(configuration.smartTurnRecheckIntervalMs)
                            }
                        }
                    }
                }
            }
        } else {
            let hitSilenceLimit = !isSpeechFrame && trailingSilenceMs >= Double(configuration.silenceDurationMs)
            if hitSilenceLimit || hitMaxTurnLimit {
                didEndSpeech = true
                measuredEndpointLatencyMs = trailingSilenceMs
                if speechDurationMs >= Double(activeMinSpeechMs) {
                    shouldCommit = true
                } else {
                    shouldClearBuffer = true
                    discardedSpeechMs = speechDurationMs
                    minSpeechThresholdMs = activeMinSpeechMs
                    // No need to transmit the trailing silent frame if the brief burst is being discarded.
                    if !isSpeechFrame {
                        chunksToSend.removeAll()
                    }
                }
                resetActiveTurnState()
            }
        }

        return Decision(
            rms: rms,
            dBFS: dBFS,
            crestFactor: crestFactor,
            isSpeechFrame: isSpeechFrame,
            isSpeaking: isSpeaking,
            didStartSpeech: didStartSpeech,
            didEndSpeech: didEndSpeech,
            shouldCommit: shouldCommit,
            shouldClearBuffer: shouldClearBuffer,
            chunksToSend: chunksToSend,
            smartTurnProbe: smartTurnProbe,
            endpointLatencyMs: measuredEndpointLatencyMs,
            speechProbability: speechProbability,
            discardedSpeechMs: discardedSpeechMs,
            minSpeechThresholdMs: minSpeechThresholdMs
        )
    }

    /// Forces any in-progress utterance to end (for example when the user mutes or stops recording).
    public mutating func forceEndTurn() -> Decision {
        guard isSpeaking else {
            pendingOnsetChunks.removeAll(keepingCapacity: true)
            pendingOnsetDurationMs = 0
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: false,
                didStartSpeech: false,
                didEndSpeech: false,
                shouldCommit: false,
                shouldClearBuffer: false,
                chunksToSend: []
            )
        }

        let minThresholdMs = effectiveMinSpeechMs
        let accumulatedSpeechMs = speechDurationMs
        let commit = accumulatedSpeechMs >= Double(minThresholdMs)
        let measuredMs = trailingSilenceMs
        resetActiveTurnState()

        return Decision(
            rms: 0.0,
            dBFS: -120.0,
            crestFactor: 0.0,
            isSpeechFrame: false,
            isSpeaking: false,
            didStartSpeech: false,
            didEndSpeech: true,
            shouldCommit: commit,
            shouldClearBuffer: !commit,
            chunksToSend: [],
            endpointLatencyMs: measuredMs,
            discardedSpeechMs: commit ? nil : accumulatedSpeechMs,
            minSpeechThresholdMs: commit ? nil : minThresholdMs
        )
    }

    /// Passive observer for `.serverVAD` (`azure_semantic_vad`) while the WebSocket is `.ready`:
    /// keeps `preRollBuffer` warm and evaluates speech activity via Silero VAD (or energy fallback)
    /// so the 60 s local idle dormancy timer resets during active speech without gating audio sent to Azure.
    @discardableResult
    public mutating func observeStandbyFrame(_ pcmData: Data) -> Bool {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else { return false }

        appendPreRoll(pcmData)
        let metrics = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || metrics.crestFactor <= configuration.maxOnsetCrestFactor

        if let speechDetector {
            if !Self.shouldRunNeuralSpeechDetector(
                rms: metrics.rms,
                isSpeaking: false,
                hasPendingOnset: false,
                preGateThreshold: configuration.sileroRMSPreGateThreshold
            ) {
                resetNeuralDetectorIfDirty()
                neuralPreGateBypassCount += 1
                if passesCrest {
                    updateNoiseFloor(with: metrics.rms)
                }
                return false
            }
            neuralDetectorDirty = true
            if let neuralEval = speechDetector.evaluate(
                pcm24kMono: pcmData,
                startThreshold: configuration.sileroStartThreshold,
                stopThreshold: configuration.sileroStopThreshold,
                isCurrentlySpeaking: false
            ) {
                return neuralEval.isSpeech
            }
        }

        let isSpeech = metrics.rms >= effectiveOnsetThreshold && metrics.rms > 0.0 && passesCrest
        if !isSpeech && passesCrest {
            updateNoiseFloor(with: metrics.rms)
        }
        return isSpeech
    }

    /// Dormant wake-up gate for `.serverVAD` (`azure_semantic_vad`) mode:
    /// evaluates the frame via Silero VAD CoreML (falling back to energy + crest factor).
    /// - On silence / non-speech: rolls `pcmData` into `preRollBuffer` and returns `nil` (stay dormant).
    /// - On speech onset: drains `preRollBuffer + [pcmData]` in chronological order for zero-clipping wake-up.
    public mutating func evaluateDormantWakeFrame(_ pcmData: Data) -> [Data]? {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else { return nil }

        let metrics = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || metrics.crestFactor <= configuration.maxOnsetCrestFactor

        let isSpeech: Bool
        if let speechDetector {
            if !Self.shouldRunNeuralSpeechDetector(
                rms: metrics.rms,
                isSpeaking: false,
                hasPendingOnset: false,
                preGateThreshold: configuration.sileroRMSPreGateThreshold
            ) {
                resetNeuralDetectorIfDirty()
                neuralPreGateBypassCount += 1
                if passesCrest {
                    updateNoiseFloor(with: metrics.rms)
                }
                appendPreRoll(pcmData)
                return nil
            }
            neuralDetectorDirty = true
            if let neuralEval = speechDetector.evaluate(
                pcm24kMono: pcmData,
                startThreshold: configuration.sileroStartThreshold,
                stopThreshold: configuration.sileroStopThreshold,
                isCurrentlySpeaking: false
            ) {
                isSpeech = neuralEval.isSpeech
            } else {
                isSpeech = metrics.rms >= effectiveOnsetThreshold && metrics.rms > 0.0 && passesCrest
                if !isSpeech && passesCrest {
                    updateNoiseFloor(with: metrics.rms)
                }
            }
        } else {
            isSpeech = metrics.rms >= effectiveOnsetThreshold && metrics.rms > 0.0 && passesCrest
            if !isSpeech && passesCrest {
                updateNoiseFloor(with: metrics.rms)
            }
        }

        guard isSpeech else {
            appendPreRoll(pcmData)
            return nil
        }

        var wakeChunks: [Data] = []
        wakeChunks.reserveCapacity(preRollBuffer.count + 1)
        wakeChunks.append(contentsOf: preRollBuffer)
        wakeChunks.append(pcmData)
        preRollBuffer.removeAll(keepingCapacity: true)
        return wakeChunks
    }

    /// Clears all speaking state, timers, turn audio buffer, noise floor, neural state, and pre-roll frames.
    public mutating func reset() {
        resetActiveTurnState()
        noiseFloorRMS = 0
        neuralPreGateBypassCount = 0
        neuralDetectorDirty = false
        preRollBuffer.removeAll(keepingCapacity: false)
        speechDetector?.reset()
    }

    private mutating func resetNeuralDetectorIfDirty() {
        guard neuralDetectorDirty else { return }
        speechDetector?.reset()
        neuralDetectorDirty = false
    }

    private mutating func resetActiveTurnState() {
        isSpeaking = false
        speechDurationMs = 0
        trailingSilenceMs = 0
        turnDurationMs = 0
        pendingOnsetChunks.removeAll(keepingCapacity: true)
        pendingOnsetDurationMs = 0
        nextSmartTurnProbeSilenceMs = nil
        turnAudioBuffer.reset()
    }

    private mutating func updateNoiseFloor(with rms: Double) {
        let cap = max(configuration.effectiveStartRMS * 1.5, 0.04)
        let sample = min(max(0.0, rms), cap)
        let alpha = sample < noiseFloorRMS ? 0.25 : 0.06
        noiseFloorRMS = noiseFloorRMS + (sample - noiseFloorRMS) * alpha
    }

    private mutating func appendPreRoll(_ chunk: Data) {
        guard configuration.preRollChunks > 0 else { return }
        preRollBuffer.append(chunk)
        while preRollBuffer.count > configuration.preRollChunks {
            preRollBuffer.removeFirst()
        }
    }
}

// MARK: - Configuration, Events & Errors

/// Runtime configuration for `AzureTranscriptionClient`.
public struct AzureTranscriptionConfiguration: Sendable, Equatable {
    public var model: String
    public var language: String?
    public var sampleRate: Int
    public var turnDetectionMode: AzureTurnDetectionMode
    public var vadConfiguration: ClientEnergyVAD.Configuration
    public var endpoint: String?
    public var customURL: String?
    public var apiVersion: String
    public var maxBufferedChunks: Int
    /// Local idle silence timeout (seconds) before proactively closing an idle WebSocket into `.dormant`
    /// while keeping local Silero VAD + `preRollBuffer` active (`<= 0` disables local auto-dormancy).
    public var idleDormancySeconds: Double

    public var serverVADEnabled: Bool {
        turnDetectionMode.serverVADEnabled
    }

    public init(
        model: AzureTranscriptionModel = .default,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD,
        vadConfiguration: ClientEnergyVAD.Configuration = .default,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1",
        maxBufferedChunks: Int = 120,
        idleDormancySeconds: Double = 60.0
    ) {
        self.init(
            rawModel: model.rawValue,
            language: language,
            sampleRate: sampleRate,
            turnDetectionMode: turnDetectionMode,
            vadConfiguration: vadConfiguration,
            endpoint: endpoint,
            customURL: customURL,
            apiVersion: apiVersion,
            maxBufferedChunks: maxBufferedChunks,
            idleDormancySeconds: idleDormancySeconds
        )
    }

    public init(
        rawModel: String,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD,
        vadConfiguration: ClientEnergyVAD.Configuration = .default,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1",
        maxBufferedChunks: Int = 120,
        idleDormancySeconds: Double = 60.0
    ) {
        self.model = rawModel
        let trimmedLang = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        self.sampleRate = max(1, sampleRate)
        self.turnDetectionMode = turnDetectionMode
        self.vadConfiguration = vadConfiguration
        self.endpoint = endpoint
        self.customURL = customURL
        self.apiVersion = apiVersion
        self.maxBufferedChunks = max(1, maxBufferedChunks)
        self.idleDormancySeconds = (idleDormancySeconds.isFinite && idleDormancySeconds > 0) ? idleDormancySeconds : 0.0
    }
}

/// Public events emitted by `AzureTranscriptionClient`.
public enum AzureTranscriptionEvent: Sendable, Equatable {
    case connected(model: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped
    case intermediateHypothesis(String)
    case delta(String)
    case completed(itemID: String, transcript: String)
    case error(code: String?, message: String)
}

/// Errors thrown by `AzureTranscriptionClient`.
public enum AzureTranscriptionError: LocalizedError, Sendable, Equatable {
    case missingEndpoint
    case invalidURL(String)
    case notConnected
    case handshakeTimeout
    case serverError(code: String?, message: String)

    public var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "Missing Azure endpoint (configure AZURE_OPENAI_ENDPOINT or supply endpoint/customURL)"
        case .invalidURL(let raw):
            return "Invalid Azure Voice Live transcription URL: \(raw)"
        case .notConnected:
            return "Azure transcription WebSocket is not connected"
        case .handshakeTimeout:
            return "Timed out waiting for Azure Voice Live session.updated handshake"
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "Azure transcription server error [\(code)]: \(message)"
            }
            return "Azure transcription server error: \(message)"
        }
    }
}

/// Protocol abstraction for standalone transcription clients (allows mocking in session orchestrators).
public protocol AzureTranscriptionTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async
    func connect() async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    func commitAudioBuffer() async throws
    func clearAudioBuffer() async throws
    /// Pops the measured client-side endpointing latency (ms) associated with the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
    /// Returns the runtime-active VAD telemetry tag (e.g. `"silero_vad"`, `"silero_vad+smart_turn"`,
    /// `"client_energy"`, `"client_energy+smart_turn"`, `"azure_semantic_vad"`, `"server_vad"`, `"manual"`),
    /// or `nil` when the transport does not expose runtime detector state.
    func activeVADMode() async -> String?
    /// Registers an optional lightweight callback fired when the transcription transport transitions
    /// into or out of silent `.dormant` mode without emitting noisy protocol events.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
}

public extension AzureTranscriptionTransport {
    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    func activeVADMode() async -> String? { nil }
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
}

private final class EndpointLatencyQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Double?] = []

    func push(_ value: Double?) {
        lock.lock()
        defer { lock.unlock() }
        if entries.count >= 16 {
            entries.removeFirst()
        }
        entries.append(value)
    }

    func pop() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard !entries.isEmpty else { return nil }
        return entries.removeFirst()
    }
}

// MARK: - AzureTranscriptionClient

/// Standalone Azure Voice Live v1 Realtime Transcription client (`intent=transcription`)
/// built directly on `URLSessionWebSocketTask` with zero external dependencies.
public actor AzureTranscriptionClient: AzureTranscriptionTransport {
    public enum HandshakeState: String, Sendable, Equatable {
        case idle
        case awaitingSessionCreated
        case awaitingSessionUpdated
        case ready
        case dormant
    }

    private enum PendingAction: Sendable {
        /// Pre-VAD audio buffered during cold-start handshake.
        case audio(Data)
        /// Already-VAD-processed audio (pre-roll + speech frames) queued during dormant wake-up;
        /// flushed directly via `sendAudioAppend` without running `vad.process` a second time.
        case rawAudio(Data)
        case commit
        case clear
    }

    private static let defaultRealtimePath = "/voice-live/realtime"
    private static let maxTrackedCommittedItemIDs = 64
    public static let defaultReconnectBackoffSeconds: [Double] = [0.5, 1.5, 3.0]

    private let config: EnvConfig
    private var configuration: AzureTranscriptionConfiguration
    private let auth: AuthProvider
    private let headersOverride: (@Sendable () async throws -> [String: String])?
    private let outboundSenderOverride: (@Sendable (String) async throws -> Void)?
    private let turnPredictor: (any AcousticTurnPredictor)?
    private let speechDetector: (any SpeechActivityDetector)?
    private let telemetry: TelemetryLogger
    private let reconnectBackoffSeconds: [Double]

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var idleDormancyTask: Task<Void, Never>?

    private var handshakeState: HandshakeState = .idle
    private var explicitlyDisconnected = false
    private var wakingFromDormant = false
    private var isFlushingPending = false
    private var serverVADSpeechActive = false
    private var reconnectCount = 0
    private var pendingActions: [PendingAction] = []
    private var committedItemIDs: [String] = []
    private var lastCommittedItemID: String?
    private var confirmedModel: String
    private var activeSessionID: String?
    private var vad: ClientEnergyVAD
    private let endpointLatencyQueue = EndpointLatencyQueue()
    private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    private var dormancyHandler: (@Sendable (Bool) -> Void)?
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    public nonisolated func consumeLastEndpointLatencyMs() -> Double? {
        endpointLatencyQueue.pop()
    }

    public init(
        config: EnvConfig = .shared,
        configuration: AzureTranscriptionConfiguration = AzureTranscriptionConfiguration(),
        auth: AuthProvider? = nil,
        headersOverride: (@Sendable () async throws -> [String: String])? = nil,
        outboundSenderOverride: (@Sendable (String) async throws -> Void)? = nil,
        turnPredictor: (any AcousticTurnPredictor)? = nil,
        useDefaultTurnPredictor: Bool? = nil,
        speechDetector: (any SpeechActivityDetector)? = nil,
        useDefaultSpeechDetector: Bool? = nil,
        telemetry: TelemetryLogger = .shared,
        reconnectBackoffSeconds: [Double] = AzureTranscriptionClient.defaultReconnectBackoffSeconds
    ) {
        self.config = config
        self.configuration = configuration
        self.auth = auth ?? AuthProvider(config: config)
        self.headersOverride = headersOverride
        self.outboundSenderOverride = outboundSenderOverride
        self.telemetry = telemetry
        self.reconnectBackoffSeconds = reconnectBackoffSeconds
        self.confirmedModel = configuration.model

        let resolvedPredictor: (any AcousticTurnPredictor)?
        if let turnPredictor {
            resolvedPredictor = turnPredictor
        } else if configuration.turnDetectionMode.serverVADEnabled {
            // Route B (`azure_semantic_vad` / `server_vad`) delegates EOU to Azure — skip loading local Smart-Turn.
            resolvedPredictor = nil
        } else {
            let shouldUseDefault = useDefaultTurnPredictor
                ?? (outboundSenderOverride == nil || config.bool("SKYDIVE_SMART_TURN", default: false))
            resolvedPredictor = shouldUseDefault
                ? SmartTurnCoreMLPredictor.loadDefaultIfAvailable(config: config)
                : nil
        }
        self.turnPredictor = resolvedPredictor

        let resolvedSpeechDetector: (any SpeechActivityDetector)?
        if let speechDetector {
            resolvedSpeechDetector = speechDetector
        } else {
            let shouldUseDefaultSpeech = useDefaultSpeechDetector ?? (outboundSenderOverride == nil)
            resolvedSpeechDetector = shouldUseDefaultSpeech
                ? SileroVADCoreMLDetector.loadDefaultIfAvailable(config: config, telemetry: telemetry)
                : nil
        }
        self.speechDetector = resolvedSpeechDetector

        self.vad = ClientEnergyVAD(
            configuration: configuration.vadConfiguration,
            predictor: resolvedPredictor,
            speechDetector: resolvedSpeechDetector
        )
    }

    // MARK: - Pure Static Builders

    /// Builds the standalone Azure Voice Live v1 transcription WebSocket URL:
    /// `wss://<prefix>.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription`
    ///
    /// Precedence: `customURL` > `endpoint` > `config["SKYDIVE_TRANSCRIPTION_URL"]` > `config.azureEndpoint`.
    /// Normalizes `https://` -> `wss://`, `http://` -> `ws://`, and `.openai.azure.com` / `.services.ai.azure.com`
    /// -> `.cognitiveservices.azure.com`. Always strips any `model` query parameter because model selection
    /// belongs exclusively in `session.update`.
    public static func buildWebSocketURL(
        config: EnvConfig = .shared,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1"
    ) throws -> URL {
        let trimmedCustom = customURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEndpoint = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envCustom = config["SKYDIVE_TRANSCRIPTION_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envEndpoint = config.azureEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawSource: String
        let preserveCustomPath: Bool

        if let c = trimmedCustom, !c.isEmpty {
            rawSource = c
            preserveCustomPath = true
        } else if let e = trimmedEndpoint, !e.isEmpty {
            rawSource = e
            preserveCustomPath = false
        } else if let ec = envCustom, !ec.isEmpty {
            rawSource = ec
            preserveCustomPath = true
        } else if let ee = envEndpoint, !ee.isEmpty {
            // Derive host prefix cleanly from EnvConfig.azureResourceHostPrefix for standard
            // single-label Azure OpenAI / AI endpoints, while preserving custom or localhost URLs.
            if let prefix = config.azureResourceHostPrefix,
               !prefix.isEmpty,
               shouldUseHostPrefixShortcut(ee) {
                rawSource = "wss://\(prefix).cognitiveservices.azure.com\(defaultRealtimePath)"
            } else {
                rawSource = ee
            }
            preserveCustomPath = false
        } else {
            throw AzureTranscriptionError.missingEndpoint
        }

        let normalizedInput = normalizeInputToURLString(rawSource)
        guard var components = URLComponents(string: normalizedInput),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty else {
            throw AzureTranscriptionError.invalidURL(rawSource)
        }

        switch scheme {
        case "https", "wss":
            components.scheme = "wss"
        case "http", "ws":
            components.scheme = "ws"
        default:
            throw AzureTranscriptionError.invalidURL(rawSource)
        }

        components.host = normalizeAzureHost(rawHost)

        if !preserveCustomPath || components.path.isEmpty || components.path == "/" {
            components.path = defaultRealtimePath
        }

        // Enforce api-version & intent=transcription and ALWAYS strip any `model` query parameter
        // (model is selected exclusively in `session.update`).
        var resolvedApiVersion = apiVersion
        var extraItems: [URLQueryItem] = []

        if preserveCustomPath, let existingItems = components.queryItems {
            for item in existingItems {
                let lowerName = item.name.lowercased()
                if lowerName == "model" || lowerName == "intent" {
                    continue
                } else if lowerName == "api-version" {
                    if let val = item.value, !val.isEmpty {
                        resolvedApiVersion = val
                    }
                } else {
                    extraItems.append(item)
                }
            }
        }

        var finalQueryItems = [
            URLQueryItem(name: "api-version", value: resolvedApiVersion),
            URLQueryItem(name: "intent", value: "transcription")
        ]
        finalQueryItems.append(contentsOf: extraItems)
        components.queryItems = finalQueryItems

        guard let url = components.url else {
            throw AzureTranscriptionError.invalidURL(rawSource)
        }
        return url
    }

    /// Builds the GA v1 standalone transcription `session.update` payload.
    /// Emits explicit JSON `null` (`NSNull()`) for `turn_detection` unless `.serverVAD` is configured.
    public static func makeSessionUpdatePayload(
        model: String = AzureTranscriptionModel.default.rawValue,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD
    ) -> [String: Any] {
        var transcription: [String: Any] = [
            "model": model
        ]
        if let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
            transcription["language"] = lang
        }

        let turnDetectionValue: Any
        switch turnDetectionMode {
        case .clientEnergyVAD, .manualCommit:
            turnDetectionValue = NSNull()
        case .serverVAD(let type, let silenceDurationMs):
            turnDetectionValue = [
                "type": type,
                "silence_duration_ms": silenceDurationMs
            ] as [String: Any]
        }

        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": sampleRate
                        ],
                        "transcription": transcription,
                        "turn_detection": turnDetectionValue
                    ]
                ]
            ]
        ]
    }

    /// Convenience overload reading all parameters from `AzureTranscriptionConfiguration`.
    public static func makeSessionUpdatePayload(
        configuration: AzureTranscriptionConfiguration
    ) -> [String: Any] {
        makeSessionUpdatePayload(
            model: configuration.model,
            language: configuration.language,
            sampleRate: configuration.sampleRate,
            turnDetectionMode: configuration.turnDetectionMode
        )
    }

    // MARK: - Event Handler & Inspection

    public func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) {
        self.eventHandler = handler
    }

    public func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {
        self.dormancyHandler = handler
        handler(handshakeState == .dormant)
    }

    public func connected() -> Bool {
        handshakeState == .ready || handshakeState == .dormant
    }

    public func currentHandshakeState() -> HandshakeState {
        handshakeState
    }

    public func totalReconnectCount() -> Int {
        reconnectCount
    }

    public func bufferedChunkCount() -> Int {
        pendingActions.reduce(0) { count, action in
            switch action {
            case .audio, .rawAudio: return count + 1
            case .commit, .clear: return count
            }
        }
    }

    public func activeModelName() -> String {
        confirmedModel
    }

    public func smartTurnEnabled() -> Bool {
        vad.predictor != nil
    }

    public func sileroVADEnabled() -> Bool {
        vad.speechDetector != nil
    }

    /// Resolves the accurate runtime VAD telemetry tag from the active turn-detection mode and
    /// loaded local CoreML detectors, reserving `"client_energy"` strictly for the energy-only fallback path.
    public static func resolveVADTag(
        turnDetectionMode: AzureTurnDetectionMode,
        hasSpeechDetector: Bool,
        hasTurnPredictor: Bool
    ) -> String {
        switch turnDetectionMode {
        case .serverVAD(let type, _):
            return type
        case .manualCommit:
            return "manual"
        case .clientEnergyVAD:
            switch (hasSpeechDetector, hasTurnPredictor) {
            case (true, true):
                return "silero_vad+smart_turn"
            case (true, false):
                return "silero_vad"
            case (false, true):
                return "client_energy+smart_turn"
            case (false, false):
                return "client_energy"
            }
        }
    }

    public func activeVADMode() async -> String? {
        Self.resolveVADTag(
            turnDetectionMode: configuration.turnDetectionMode,
            hasSpeechDetector: vad.speechDetector != nil,
            hasTurnPredictor: vad.predictor != nil
        )
    }

    // MARK: - Connection Lifecycle

    public func connect() async throws {
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: nil)
        explicitlyDisconnected = false
        confirmedModel = configuration.model
        vad.reset()

        try await openWebSocketConnection()
    }

    private func openWebSocketConnection() async throws {
        let url = try Self.buildWebSocketURL(
            config: config,
            endpoint: configuration.endpoint,
            customURL: configuration.customURL,
            apiVersion: configuration.apiVersion
        )

        if outboundSenderOverride != nil {
            if let headersOverride {
                _ = try await headersOverride()
            }
            guard !explicitlyDisconnected else { return }
            handshakeState = .awaitingSessionCreated
            return
        }

        let headers = try await resolveRequestHeaders()
        guard !explicitlyDisconnected else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let urlSession = URLSession(configuration: .default)
        let ws = urlSession.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        self.session = urlSession
        self.task = ws
        self.handshakeState = .awaitingSessionCreated

        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(ws)
        }
    }

    /// Suspends until `session.updated` completes the GA v1 handshake, or throws on error/disconnect/timeout.
    public func waitUntilReady(timeoutSeconds: Double = 10.0) async throws {
        if handshakeState == .ready { return }
        if handshakeState == .idle {
            throw AzureTranscriptionError.notConnected
        }

        let waiterID = UUID()
        let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.failReadyWaiter(id: waiterID, error: AzureTranscriptionError.handshakeTimeout)
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if self.handshakeState == .ready {
                    cont.resume()
                } else if self.handshakeState == .idle {
                    cont.resume(throwing: AzureTranscriptionError.notConnected)
                } else {
                    self.readyWaiters[waiterID] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failReadyWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    /// Resolves Azure authentication headers (`Authorization: Bearer ...` or `api-key`) via `AuthProvider.azureHeaders()`.
    public func resolveRequestHeaders() async throws -> [String: String] {
        if let headersOverride {
            return try await headersOverride()
        }
        return try await auth.azureHeaders()
    }

    public func disconnect() {
        explicitlyDisconnected = true
        cancelIdleDormancyTimer()
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        serverVADSpeechActive = false
        teardownConnection(emitDisconnectedReason: nil)
    }

    /// Updates session configuration; sends a fresh `session.update` immediately if already ready.
    public func updateSession(_ newConfiguration: AzureTranscriptionConfiguration) async throws {
        self.configuration = newConfiguration
        self.vad = ClientEnergyVAD(
            configuration: newConfiguration.vadConfiguration,
            predictor: newConfiguration.turnDetectionMode.serverVADEnabled ? nil : turnPredictor,
            speechDetector: speechDetector
        )
        serverVADSpeechActive = false
        if handshakeState == .ready || handshakeState == .awaitingSessionUpdated {
            try await sendSessionUpdate()
        }
        if handshakeState == .ready {
            resetIdleDormancyTimer()
        }
    }

    // MARK: - Audio Streaming & Commits

    /// Streams 24 kHz mono PCM16 audio chunks.
    /// - When `.ready`: runs local VAD / streams directly.
    /// - When `.dormant`: runs local VAD with rolling `preRollBuffer`; stays dormant on silence
    ///   (zero idle reconnects/cost) and triggers a zero-clipping non-blocking reconnect on speech onset.
    /// - When handshaking: buffers frames cleanly in FIFO order (processing through VAD once during
    ///   dormant wake-up so `flushPendingActions()` never double-VADs).
    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty, !explicitlyDisconnected else { return }

        if handshakeState == .ready && !isFlushingPending {
            await processReadyAudioChunk(pcmData)
            return
        }

        if handshakeState == .dormant {
            await processDormantAudioChunk(pcmData)
            return
        }

        if shouldBufferBeforeReady() {
            if wakingFromDormant && configuration.turnDetectionMode == .clientEnergyVAD {
                processVADAndQueueRawActions(pcmData)
            } else {
                enqueuePendingAudio(pcmData)
            }
        }
    }

    /// Explicitly commits the server's input audio buffer (`{"type": "input_audio_buffer.commit"}`).
    /// Used in `.manualCommit` mode or when forcing an early commit.
    public func commitAudioBuffer() async throws {
        guard !explicitlyDisconnected else { throw AzureTranscriptionError.notConnected }

        if handshakeState == .ready && !isFlushingPending {
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                let measuredMs = vad.trailingSilenceMs
                vad.reset()
                endpointLatencyQueue.push(measuredMs)
                eventHandler?(.speechStopped)
            }
            try await sendJSON(["type": "input_audio_buffer.commit"])
            resetIdleDormancyTimer()
            return
        }

        if handshakeState == .dormant {
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                let measuredMs = vad.trailingSilenceMs
                vad.reset()
                endpointLatencyQueue.push(measuredMs)
                eventHandler?(.speechStopped)
            }
            pendingActions.append(.commit)
            triggerDormantReconnectIfNeeded()
            return
        }

        if shouldBufferBeforeReady() {
            pendingActions.append(.commit)
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Clears any uncommitted audio on the server (`{"type": "input_audio_buffer.clear"}`) and resets local VAD.
    public func clearAudioBuffer() async throws {
        vad.reset()
        serverVADSpeechActive = false
        if handshakeState == .ready && !isFlushingPending {
            try await sendJSON(["type": "input_audio_buffer.clear"])
            resetIdleDormancyTimer()
            return
        }

        if handshakeState == .dormant {
            pendingActions.removeAll()
            return
        }

        if shouldBufferBeforeReady() {
            pendingActions.removeAll()
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Forces any active `.clientEnergyVAD` utterance to finish (committing if `minSpeechMs` was met,
    /// or silently clearing the buffer otherwise without emitting `.speechStopped`).
    public func flushTurnIfSpeaking() async throws {
        guard configuration.turnDetectionMode == .clientEnergyVAD else { return }
        let decision = vad.forceEndTurn()
        if decision.shouldCommit {
            endpointLatencyQueue.push(decision.endpointLatencyMs)
            eventHandler?(.speechStopped)
        }
        guard handshakeState == .ready else { return }
        if decision.shouldCommit {
            try await sendJSON(["type": "input_audio_buffer.commit"])
            resetIdleDormancyTimer()
        } else if decision.shouldClearBuffer {
            logShortBurstDiscarded(decision, reason: "flush_turn")
            try await sendJSON(["type": "input_audio_buffer.clear"])
            resetIdleDormancyTimer()
        }
    }

    // MARK: - Server Event Handling (Deterministic Injection Point)

    /// Parses and applies one raw JSON server event frame.
    /// Exposed as a public `async` method so tests can deterministically drive every protocol transition.
    public func handleServerEventJSON(_ rawJSON: String) async {
        guard let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "session.created":
            if let sessionObj = json["session"] as? [String: Any],
               let id = sessionObj["id"] as? String, !id.isEmpty {
                activeSessionID = id
            }
            if handshakeState == .idle || handshakeState == .awaitingSessionCreated {
                explicitlyDisconnected = false
                handshakeState = .awaitingSessionUpdated
                do {
                    try await sendSessionUpdate()
                } catch {
                    let message = error.localizedDescription
                    eventHandler?(.error(code: "session_update_failed", message: message))
                    failAllReadyWaiters(error: error)
                }
            }

        case "session.updated":
            if let resolvedModel = extractConfirmedModel(from: json) {
                confirmedModel = resolvedModel
            }
            if let sessionObj = json["session"] as? [String: Any],
               let id = sessionObj["id"] as? String, !id.isEmpty {
                activeSessionID = id
            }
            let wasReady = (handshakeState == .ready)
            let wasDormant = (handshakeState == .dormant)
            wakingFromDormant = false
            handshakeState = .ready
            explicitlyDisconnected = false
            if wasDormant {
                dormancyHandler?(false)
            }
            resumeAllReadyWaiters()
            if !wasReady {
                eventHandler?(.connected(model: confirmedModel))
            }
            await flushPendingActions()
            scheduleIdleDormancyTimerIfNeeded()

        case "input_audio_buffer.speech_started":
            serverVADSpeechActive = true
            cancelIdleDormancyTimer()
            eventHandler?(.speechStarted)

        case "input_audio_buffer.speech_stopped":
            serverVADSpeechActive = false
            endpointLatencyQueue.push(nil)
            eventHandler?(.speechStopped)
            resetIdleDormancyTimer()

        case "input_audio_buffer.committed":
            if let itemID = json["item_id"] as? String, !itemID.isEmpty {
                recordCommittedItemID(itemID)
            }

        case "input_audio_buffer.cleared":
            break

        case "conversation.item.input_audio_transcription.intermediate":
            let rawText = (json["transcript"] as? String)
                ?? (json["delta"] as? String)
                ?? (json["text"] as? String)
            if let trimmed = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                eventHandler?(.intermediateHypothesis(trimmed))
            }

        case "conversation.item.input_audio_transcription.delta":
            let deltaText = (json["delta"] as? String)
                ?? (json["transcript"] as? String)
            if let deltaText, !deltaText.isEmpty {
                eventHandler?(.delta(deltaText))
            }

        case "conversation.item.input_audio_transcription.completed":
            serverVADSpeechActive = false
            let itemID = resolveCompletedItemID(from: json)
            if let rawTranscript = json["transcript"] as? String {
                let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    eventHandler?(.completed(itemID: itemID, transcript: trimmed))
                }
            }
            if handshakeState == .ready && !vad.isSpeaking {
                resetIdleDormancyTimer()
            }

        case "conversation.item.input_audio_transcription.failed":
            if let itemID = json["item_id"] as? String, !itemID.isEmpty {
                removeCommittedItemID(itemID)
            }
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Transcription failed")
            eventHandler?(.error(code: code, message: message))

        case "error":
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Azure transcription error")
            if Self.isSessionIdleTimeoutError(code: code, message: message) {
                enterDormantState(reason: code ?? "session_idle_timeout")
                return
            }
            eventHandler?(.error(code: code, message: message))
            if handshakeState != .ready {
                failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: code, message: message))
            }

        default:
            break
        }
    }

    /// Simulates a WebSocket receive-loop EOF/close for deterministic unit testing
    /// (such as the ~30ms follow-up close after `session_idle_timeout`, or an unexpected transient drop).
    public func simulateTransportDropForTesting(reason: String = "WebSocket closed") async {
        await handleTransportDrop(reason: reason)
    }

    /// Pure classifier for Azure Voice Live 900s idle-timeout errors that should transition into silent dormancy.
    public static func isSessionIdleTimeoutError(code: String?, message: String) -> Bool {
        if let code = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           code == "session_idle_timeout" || code == "idle_timeout" {
            return true
        }
        let lowerMsg = message.lowercased()
        return lowerMsg.contains("session_idle_timeout")
            || lowerMsg.contains("idle timeout")
            || lowerMsg.contains("inactivity timeout")
    }

    // MARK: - Dormancy & Reconnect Pipeline

    private func enterDormantState(reason: String) {
        guard !explicitlyDisconnected else { return }
        telemetry.logEvent("transcription.dormant", fields: [
            "reason": reason
        ])
        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .dormant
        wakingFromDormant = false
        isFlushingPending = false
        // Keep `vad` intact so `preRollBuffer` continues rolling across dormancy!
        pendingActions.removeAll()
        committedItemIDs.removeAll()
        lastCommittedItemID = nil
        activeSessionID = nil
        if !wasDormant {
            dormancyHandler?(true)
        }
        failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: reason, message: "Session entered dormant state"))
    }

    private func cancelIdleDormancyTimer() {
        idleDormancyTask?.cancel()
        idleDormancyTask = nil
    }

    private func scheduleIdleDormancyTimerIfNeeded() {
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.idleDormancySeconds > 0,
              !vad.isSpeaking,
              !serverVADSpeechActive else {
            return
        }
        guard idleDormancyTask == nil else { return }
        let timeoutSeconds = configuration.idleDormancySeconds
        let timeoutNanos = UInt64(max(1.0, timeoutSeconds * 1_000_000_000.0))
        idleDormancyTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleLocalIdleTimeout()
        }
    }

    private func resetIdleDormancyTimer() {
        cancelIdleDormancyTimer()
        scheduleIdleDormancyTimerIfNeeded()
    }

    private func handleLocalIdleTimeout() {
        idleDormancyTask = nil
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.idleDormancySeconds > 0,
              !vad.isSpeaking,
              !serverVADSpeechActive,
              !isFlushingPending else {
            return
        }
        enterDormantState(reason: "local_idle_timeout")
    }

    private func processDormantAudioChunk(_ pcmData: Data) async {
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            let triggeredSpeech = processVADAndQueueRawActions(pcmData)
            if triggeredSpeech {
                triggerDormantReconnectIfNeeded()
            }

        case .serverVAD:
            guard let wakeChunks = vad.evaluateDormantWakeFrame(pcmData) else {
                return
            }
            for chunk in wakeChunks {
                enqueuePendingRawAudio(chunk)
            }
            triggerDormantReconnectIfNeeded()

        case .manualCommit:
            enqueuePendingRawAudio(pcmData)
            triggerDormantReconnectIfNeeded()
        }
    }

    /// Runs `vad.process(pcmData)` once and queues resulting pre-roll/speech chunks as `.rawAudio`
    /// (plus `.commit`/`.clear` if the turn ends) so `flushPendingActions()` never runs VAD twice.
    /// Returns `true` if speech activity occurred (meaning wake-up reconnect is needed).
    @discardableResult
    private func processVADAndQueueRawActions(_ pcmData: Data) -> Bool {
        let decision = vad.process(pcmData)
        if let probe = decision.smartTurnProbe {
            logSmartTurnProbe(probe)
        }
        guard decision.didStartSpeech || !decision.chunksToSend.isEmpty || decision.didEndSpeech else {
            return false
        }
        if decision.didStartSpeech {
            eventHandler?(.speechStarted)
        }
        for chunk in decision.chunksToSend {
            enqueuePendingRawAudio(chunk)
        }
        if decision.shouldCommit {
            endpointLatencyQueue.push(decision.endpointLatencyMs)
            eventHandler?(.speechStopped)
            pendingActions.append(.commit)
        } else if decision.shouldClearBuffer {
            // Silently clear discarded short noise without emitting `.speechStopped`,
            // preventing AgentSession HUD from getting stuck in "转写中…".
            logShortBurstDiscarded(decision, reason: "pending_handshake")
            pendingActions.append(.clear)
        }
        return true
    }

    private func triggerDormantReconnectIfNeeded() {
        guard !explicitlyDisconnected, handshakeState == .dormant, reconnectTask == nil else {
            return
        }
        wakingFromDormant = true
        handshakeState = .awaitingSessionCreated
        dormancyHandler?(false)
        reconnectCount += 1
        telemetry.logEvent("transcription.wake_reconnect", fields: [
            "attempt": reconnectCount
        ])

        if outboundSenderOverride != nil {
            if let headersOverride {
                reconnectTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await headersOverride()
                    } catch {
                        await self.handleDormantReconnectFailure(error)
                    }
                    await self.clearReconnectTaskIfFinished()
                }
            }
            return
        }

        reconnectTask = Task { [weak self] in
            await self?.runReconnectWithBackoff(
                reason: "dormant_wake",
                immediateFirstAttempt: true,
                fallbackDisconnectReason: "Failed to reconnect transcription after dormant wake-up"
            )
        }
    }

    private func handleDormantReconnectFailure(_ error: Error) {
        guard !explicitlyDisconnected else { return }
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: error.localizedDescription)
    }

    private func clearReconnectTaskIfFinished() {
        reconnectTask = nil
    }

    private func runReconnectWithBackoff(
        reason: String,
        immediateFirstAttempt: Bool,
        fallbackDisconnectReason: String
    ) async {
        defer { reconnectTask = nil }

        let delays: [Double] = immediateFirstAttempt
            ? ([0.0] + reconnectBackoffSeconds)
            : reconnectBackoffSeconds

        var lastError: String = fallbackDisconnectReason

        for (index, delay) in delays.enumerated() {
            guard !Task.isCancelled, !explicitlyDisconnected else { return }

            if delay > 0 {
                let nanos = UInt64(max(0.0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled, !explicitlyDisconnected else { return }
            }

            if index > 0 || !immediateFirstAttempt {
                reconnectCount += 1
            }

            do {
                closeWebSocketOnly()
                try await openWebSocketConnection()
                if outboundSenderOverride != nil {
                    telemetry.logEvent("transcription.reconnected", fields: [
                        "reason": reason,
                        "attempt": index + 1
                    ])
                    return
                }
                try await waitUntilReady(timeoutSeconds: 10.0)
                telemetry.logEvent("transcription.reconnected", fields: [
                    "reason": reason,
                    "attempt": index + 1
                ])
                return
            } catch {
                lastError = error.localizedDescription
                closeWebSocketOnly()
            }
        }

        guard !Task.isCancelled, !explicitlyDisconnected else { return }
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: lastError)
    }

    private func handleReceiveLoopFailure(from ws: URLSessionWebSocketTask, reason: String) async {
        // Ignore stale EOF/close callbacks from an older socket after dormancy or reconnect.
        guard ws === self.task else { return }
        await handleTransportDrop(reason: reason)
    }

    private func handleTransportDrop(reason: String) async {
        // Suppress follow-up EOF/close errors after explicit disconnect or silent dormancy.
        guard !explicitlyDisconnected, handshakeState != .dormant else { return }
        guard reconnectTask == nil else { return }

        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        closeWebSocketOnly()
        handshakeState = .idle
        telemetry.logEvent("transcription.transient_drop", fields: [
            "reason": reason
        ])

        reconnectTask = Task { [weak self] in
            await self?.runReconnectWithBackoff(
                reason: "transient_drop",
                immediateFirstAttempt: false,
                fallbackDisconnectReason: reason
            )
        }
    }

    private func closeWebSocketOnly() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - Private Pipeline Helpers

    private func shouldBufferBeforeReady() -> Bool {
        if isFlushingPending { return true }
        switch handshakeState {
        case .awaitingSessionCreated, .awaitingSessionUpdated:
            return true
        case .idle:
            // Allow deterministic pre-handshake buffering in test mode (when outboundSenderOverride is injected)
            // unless disconnect() was explicitly called.
            return outboundSenderOverride != nil && !explicitlyDisconnected
        case .ready, .dormant:
            return false
        }
    }

    private func enqueuePendingAudio(_ pcmData: Data) {
        pendingActions.append(.audio(pcmData))
        trimPendingAudioIfNeeded()
    }

    private func enqueuePendingRawAudio(_ pcmData: Data) {
        pendingActions.append(.rawAudio(pcmData))
        trimPendingAudioIfNeeded()
    }

    private func trimPendingAudioIfNeeded() {
        var audioCount = bufferedChunkCount()
        while audioCount > configuration.maxBufferedChunks {
            if let oldestAudioIndex = pendingActions.firstIndex(where: {
                switch $0 {
                case .audio, .rawAudio: return true
                case .commit, .clear: return false
                }
            }) {
                pendingActions.remove(at: oldestAudioIndex)
                audioCount -= 1
            } else {
                break
            }
        }
    }

    private func flushPendingActions() async {
        guard !isFlushingPending else { return }
        isFlushingPending = true
        defer { isFlushingPending = false }

        while handshakeState == .ready && !pendingActions.isEmpty {
            let next = pendingActions.removeFirst()
            switch next {
            case .audio(let chunk):
                await processReadyAudioChunk(chunk)
            case .rawAudio(let chunk):
                await sendAudioAppend(chunk)
            case .commit:
                if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                    let measuredMs = vad.trailingSilenceMs
                    vad.reset()
                    endpointLatencyQueue.push(measuredMs)
                    eventHandler?(.speechStopped)
                }
                try? await sendJSON(["type": "input_audio_buffer.commit"])
            case .clear:
                try? await sendJSON(["type": "input_audio_buffer.clear"])
            }
        }
    }

    private func processReadyAudioChunk(_ pcmData: Data) async {
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            let decision = vad.process(pcmData)
            if let probe = decision.smartTurnProbe {
                logSmartTurnProbe(probe)
            }
            if decision.didStartSpeech || vad.isSpeaking {
                cancelIdleDormancyTimer()
            }
            if decision.didStartSpeech {
                eventHandler?(.speechStarted)
            }
            for chunk in decision.chunksToSend {
                await sendAudioAppend(chunk)
            }
            if decision.shouldCommit {
                endpointLatencyQueue.push(decision.endpointLatencyMs)
                eventHandler?(.speechStopped)
                try? await sendJSON(["type": "input_audio_buffer.commit"])
                resetIdleDormancyTimer()
            } else if decision.shouldClearBuffer {
                // Short noise (< minSpeechMs): clear server buffer silently without emitting
                // `.speechStopped`, because no `.completed` will arrive and emitting `.speechStopped`
                // would permanently stall AgentSession HUD in "转写中…".
                logShortBurstDiscarded(decision, reason: "ready")
                try? await sendJSON(["type": "input_audio_buffer.clear"])
                resetIdleDormancyTimer()
            } else if !vad.isSpeaking && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }

        case .serverVAD:
            let standbySpeech = vad.observeStandbyFrame(pcmData)
            if standbySpeech {
                resetIdleDormancyTimer()
            } else if !serverVADSpeechActive && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
            await sendAudioAppend(pcmData)

        case .manualCommit:
            if idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
            await sendAudioAppend(pcmData)
        }
    }

    private func logShortBurstDiscarded(_ decision: ClientEnergyVAD.Decision, reason: String) {
        var fields: [String: Any] = [
            "reason": reason,
            "detector": vad.speechDetector?.name ?? "energy",
            "min_speech_ms": decision.minSpeechThresholdMs ?? vad.effectiveMinSpeechMs
        ]
        if let speechMs = decision.discardedSpeechMs {
            fields["speech_ms"] = (speechMs * 10.0).rounded() / 10.0
        }
        if let prob = decision.speechProbability {
            fields["speech_prob"] = (Double(prob) * 1000.0).rounded() / 1000.0
        }
        telemetry.logEvent("vad.short_burst_discarded", fields: fields)
    }

    private func logSmartTurnProbe(_ probe: ClientEnergyVAD.SmartTurnProbeResult) {
        var fields: [String: Any] = [
            "infer_ms": (probe.inferenceMs * 100.0).rounded() / 100.0,
            "trailing_silence_ms": (probe.trailingSilenceMs * 10.0).rounded() / 10.0,
            "decision": probe.decision
        ]
        if let probability = probe.probability {
            fields["prob"] = (probability * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("smart_turn.probe", fields: fields)
    }

    private func sendAudioAppend(_ pcmData: Data) async {
        guard handshakeState == .ready, !pcmData.isEmpty else { return }
        try? await sendJSON([
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString()
        ])
    }

    private func sendSessionUpdate() async throws {
        let payload = Self.makeSessionUpdatePayload(configuration: configuration)
        try await sendJSON(payload)
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let text = String(data: data, encoding: .utf8) else { return }
        if let override = outboundSenderOverride {
            try await override(text)
            return
        }
        guard let ws = task, handshakeState != .idle else {
            throw AzureTranscriptionError.notConnected
        }
        try await ws.send(.string(text))
    }

    private func runReceiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                switch message {
                case .string(let text):
                    await handleServerEventJSON(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        await handleServerEventJSON(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    let closeNote: String
                    if let reasonData = ws.closeReason,
                       let reasonText = String(data: reasonData, encoding: .utf8),
                       !reasonText.isEmpty {
                        closeNote = "\(error.localizedDescription) (\(reasonText))"
                    } else {
                        closeNote = error.localizedDescription
                    }
                    await handleReceiveLoopFailure(from: ws, reason: closeNote)
                }
                break
            }
        }
    }

    private func teardownConnection(emitDisconnectedReason reason: String?) {
        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .idle
        wakingFromDormant = false
        isFlushingPending = false
        pendingActions.removeAll()
        committedItemIDs.removeAll()
        lastCommittedItemID = nil
        activeSessionID = nil
        vad.reset()
        if wasDormant {
            dormancyHandler?(false)
        }
        failAllReadyWaiters(error: AzureTranscriptionError.notConnected)
        if let reason {
            eventHandler?(.disconnected(reason: reason))
        }
    }

    // MARK: - Correlation & Parsing Helpers

    private func recordCommittedItemID(_ itemID: String) {
        lastCommittedItemID = itemID
        committedItemIDs.append(itemID)
        while committedItemIDs.count > Self.maxTrackedCommittedItemIDs {
            committedItemIDs.removeFirst()
        }
    }

    private func removeCommittedItemID(_ itemID: String) {
        if let idx = committedItemIDs.firstIndex(of: itemID) {
            committedItemIDs.remove(at: idx)
        }
    }

    private func resolveCompletedItemID(from json: [String: Any]) -> String {
        if let explicitID = json["item_id"] as? String, !explicitID.isEmpty {
            removeCommittedItemID(explicitID)
            return explicitID
        }
        if !committedItemIDs.isEmpty {
            return committedItemIDs.removeFirst()
        }
        return lastCommittedItemID ?? ""
    }

    private func extractConfirmedModel(from json: [String: Any]) -> String? {
        guard let sessionObj = json["session"] as? [String: Any] else { return nil }
        if let audioObj = sessionObj["audio"] as? [String: Any],
           let inputObj = audioObj["input"] as? [String: Any],
           let transcriptionObj = inputObj["transcription"] as? [String: Any],
           let model = transcriptionObj["model"] as? String, !model.isEmpty {
            return model
        }
        if let legacyObj = sessionObj["input_audio_transcription"] as? [String: Any],
           let model = legacyObj["model"] as? String, !model.isEmpty {
            return model
        }
        return nil
    }

    private func extractErrorInfo(from json: [String: Any], fallbackMessage: String) -> (code: String?, message: String) {
        let errObj = json["error"] as? [String: Any]
        let code: String? = (errObj?["code"] as? String)
            ?? (errObj?["code"] as? Int).map(String.init)
            ?? (json["code"] as? String)
            ?? (json["code"] as? Int).map(String.init)
        let message = (errObj?["message"] as? String)
            ?? (json["message"] as? String)
            ?? fallbackMessage
        return (code, message)
    }

    private func resumeAllReadyWaiters() {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for cont in waiters.values {
            cont.resume()
        }
    }

    private func failAllReadyWaiters(error: Error) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for cont in waiters.values {
            cont.resume(throwing: error)
        }
    }

    private func failReadyWaiter(id: UUID, error: Error) {
        if let cont = readyWaiters.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    // MARK: - URL Normalization Helpers

    private static func shouldUseHostPrefixShortcut(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.contains("localhost") || lower.contains("127.0.0.1") || lower.contains("[::1]") || lower.hasPrefix("http://") || lower.hasPrefix("ws://") {
            return false
        }
        guard let host = URL(string: raw)?.host?.lowercased() else {
            return !raw.contains(".") && !raw.contains("://")
        }
        let standardSuffixes = [
            ".openai.azure.com",
            ".cognitiveservices.azure.com",
            ".services.ai.azure.com"
        ]
        for suffix in standardSuffixes where host.hasSuffix(suffix) {
            let prefix = host.dropLast(suffix.count)
            return !prefix.isEmpty && !prefix.contains(".")
        }
        return false
    }

    private static func normalizeInputToURLString(_ raw: String) -> String {
        if raw.contains("://") {
            return raw
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]") {
            return "ws://\(raw)"
        }
        if raw.contains(".") {
            return "wss://\(raw)"
        }
        // Bare Azure resource prefix such as "voice-live-tip-resource".
        let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "wss://\(cleaned).cognitiveservices.azure.com\(defaultRealtimePath)"
    }

    private static func normalizeAzureHost(_ host: String) -> String {
        let lower = host.lowercased()
        let suffixesToNormalize = [
            ".openai.azure.com",
            ".services.ai.azure.com"
        ]
        for suffix in suffixesToNormalize where lower.hasSuffix(suffix) {
            let prefixLength = host.count - suffix.count
            let prefix = String(host.prefix(prefixLength))
            if !prefix.isEmpty {
                return "\(prefix).cognitiveservices.azure.com"
            }
        }
        return host
    }
}
