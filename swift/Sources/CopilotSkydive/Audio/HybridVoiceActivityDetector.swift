import Foundation

// MARK: - Turn Detection

/// Turn detection strategy for standalone Azure Voice Live v1 transcription sessions.
public enum AzureTurnDetectionMode: Sendable, Equatable {
    /// Pure-Swift client-side hybrid VAD (`turn_detection: null` in `session.update`).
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

// MARK: - Utterance Acoustic Metrics

/// Acoustic energy and duration summary computed across the speech frames of a single
/// local-VAD utterance (excluding pre-roll and trailing silence).
public struct SpeechUtteranceMetrics: Equatable, Sendable {
    public let peakRMS: Double
    public let meanRMS: Double
    public let speechDurationMs: Double
    public let frameCount: Int

    public init(
        peakRMS: Double,
        meanRMS: Double,
        speechDurationMs: Double,
        frameCount: Int
    ) {
        self.peakRMS = peakRMS
        self.meanRMS = meanRMS
        self.speechDurationMs = speechDurationMs
        self.frameCount = frameCount
    }
}

// MARK: - HybridVoiceActivityDetector

/// 3-stage local Voice Activity & End-of-Utterance detector for 24 kHz mono PCM16 frames:
/// 1. Cheap linear RMS pre-gate + energy/crest-factor fallback (`sileroRMSPreGateThreshold`, `noiseFloorRMS`)
/// 2. Optional CoreML Silero VAD frame speech classifier (`SpeechActivityDetector`)
/// 3. Optional CoreML Smart-Turn v3.2 semantic end-of-turn predictor (`AcousticTurnPredictor`)
///    + near-field utterance peak RMS gate (`minUtterancePeakRMS`) to reject far-field office speech
///    before committing to ASR.
///
/// Uses sample counts (rather than wall-clock time) so timing is 100% deterministic in unit tests.
public final class HybridVoiceActivityDetector: @unchecked Sendable {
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

        /// Trailing silence duration (ms) before the standard Smart-Turn acoustic end-of-turn probe (default `480` ms).
        public var smartTurnProbeSilenceMs: Int

        /// Re-probe interval (ms) while trailing silence continues after an incomplete prediction (default `80` ms).
        public var smartTurnRecheckIntervalMs: Int

        /// Smart-Turn end-of-turn probability threshold in `[0, 1]` (commit when `>= threshold`).
        public var smartTurnThreshold: Double

        /// Minimum trailing silence duration (ms) before running a stepped high-confidence early
        /// Smart-Turn probe (default `380` ms, 40 ms frame-aligned -> `400` ms, clearing 240–360 ms
        /// intra-sentence punctuation pauses). Active only when `> 0` and `< smartTurnProbeSilenceMs`.
        public var earlySmartTurnMinSilenceMs: Int

        /// Explicit override for `earlySmartTurnThreshold`, or `nil` when defaulted (allows env
        /// overrides to apply cleanly even when `smartTurnThreshold > defaultEarlySmartTurnThreshold`).
        private var earlySmartTurnThresholdOverride: Double?

        /// Stricter completion probability threshold in `[0, 1]` required to commit early during
        /// `[earlySmartTurnMinSilenceMs, smartTurnProbeSilenceMs)` (default `0.91`), never below `effectiveSmartTurnThreshold`.
        public var earlySmartTurnThreshold: Double {
            get {
                let standard = effectiveSmartTurnThreshold
                let raw = earlySmartTurnThresholdOverride ?? Self.defaultEarlySmartTurnThreshold
                let clamped = raw.isFinite ? min(1.0, max(0.0, raw)) : standard
                return max(standard, clamped)
            }
            set {
                earlySmartTurnThresholdOverride = newValue.isFinite
                    ? min(1.0, max(0.0, newValue))
                    : effectiveSmartTurnThreshold
            }
        }

        internal var hasExplicitEarlySmartTurnThreshold: Bool {
            earlySmartTurnThresholdOverride != nil
        }

        /// Enables opt-in observation-only passive shadow probes at `240` ms and `320` ms trailing silence
        /// (strictly below `earlySmartTurnMinSilenceMs` / `smartTurnProbeSilenceMs`, default `false`).
        /// Records telemetry only and NEVER commits early.
        public var smartTurnShadowProbesEnabled: Bool

        /// Hard silence cap (ms) forcing a commit when Smart-Turn keeps predicting incomplete.
        public var smartTurnMaxSilenceMs: Int

        /// Trailing silence duration (ms) at which a tentative cloud ASR commit starts while keeping
        /// the parallel continuation guard active until `smartTurnMaxSilenceMs` (default `800` ms; `0` disables).
        /// Active strictly when `smartTurnTentativeCommitMs > smartTurnProbeSilenceMs && smartTurnTentativeCommitMs < smartTurnMaxSilenceMs`.
        public var smartTurnTentativeCommitMs: Int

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

        /// Default minimum utterance peak linear RMS required for a completed local-VAD utterance
        /// to commit to ASR (`0.015`, well above Mac mic floor `~0.002` and far-field coworker speech,
        /// well below near-field laptop mic speech `0.04–0.25`). Set `0` to disable.
        public static let defaultMinUtterancePeakRMS: Double = EnvConfig.defaultVADMinUtterancePeakRMS

        public static let defaultSmartTurnProbeSilenceMs: Int = EnvConfig.defaultSmartTurnProbeSilenceMs
        public static let defaultSmartTurnRecheckIntervalMs: Int = EnvConfig.defaultSmartTurnRecheckIntervalMs
        public static let defaultEarlySmartTurnMinSilenceMs: Int = EnvConfig.defaultSmartTurnEarlyMinSilenceMs
        public static let defaultEarlySmartTurnThreshold: Double = EnvConfig.defaultSmartTurnEarlyThreshold
        public static let defaultSmartTurnTentativeCommitMs: Int = EnvConfig.defaultSmartTurnTentativeCommitMs
        public static let defaultSmartTurnShadowProbesEnabled: Bool = EnvConfig.defaultSmartTurnShadowProbesEnabled
        public static let shadowProbeMilestonesMs: (first: Int, second: Int) = (240, 320)

        /// Normalized linear RMS pre-gate threshold in `[0, 1]` before running CoreML Silero VAD while idle.
        /// Set `<= 0` to disable pre-gating and evaluate Silero unconditionally on every frame.
        public var sileroRMSPreGateThreshold: Double

        /// Minimum utterance peak linear RMS in `[0, 0.5]` required to commit a completed utterance to ASR.
        /// Utterances whose speech-frame peak RMS stays strictly below this floor are rejected before commit
        /// (`shouldClearBuffer = true`, `rejectedAsFarField = true`). Set `<= 0` to disable.
        public var minUtterancePeakRMS: Double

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
            smartTurnProbeSilenceMs: Int = Configuration.defaultSmartTurnProbeSilenceMs,
            smartTurnRecheckIntervalMs: Int = Configuration.defaultSmartTurnRecheckIntervalMs,
            smartTurnThreshold: Double = 0.50,
            smartTurnMaxSilenceMs: Int = 1200,
            sileroStartThreshold: Float = 0.50,
            sileroStopThreshold: Float = 0.35,
            neuralMinSpeechMs: Int = 80,
            neuralMinOnsetFrames: Int = 1,
            sileroRMSPreGateThreshold: Double = Configuration.defaultSileroRMSPreGateThreshold,
            minUtterancePeakRMS: Double = Configuration.defaultMinUtterancePeakRMS,
            earlySmartTurnMinSilenceMs: Int = Configuration.defaultEarlySmartTurnMinSilenceMs,
            earlySmartTurnThreshold: Double? = nil,
            smartTurnShadowProbesEnabled: Bool = Configuration.defaultSmartTurnShadowProbesEnabled,
            smartTurnTentativeCommitMs: Int = Configuration.defaultSmartTurnTentativeCommitMs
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
            let resolvedStandardThreshold = smartTurnThreshold.isFinite
                ? min(1.0, max(0.0, smartTurnThreshold))
                : 0.50
            self.smartTurnThreshold = resolvedStandardThreshold
            self.earlySmartTurnMinSilenceMs = max(0, earlySmartTurnMinSilenceMs)
            if let explicitEarly = earlySmartTurnThreshold {
                self.earlySmartTurnThresholdOverride = explicitEarly.isFinite
                    ? min(1.0, max(0.0, explicitEarly))
                    : resolvedStandardThreshold
            } else {
                self.earlySmartTurnThresholdOverride = nil
            }
            self.smartTurnShadowProbesEnabled = smartTurnShadowProbesEnabled
            self.smartTurnMaxSilenceMs = max(resolvedProbeSilenceMs, smartTurnMaxSilenceMs)
            self.smartTurnTentativeCommitMs = max(0, smartTurnTentativeCommitMs)
            let clampedStart = min(1.0, max(0.0, sileroStartThreshold))
            self.sileroStartThreshold = clampedStart
            self.sileroStopThreshold = min(clampedStart, max(0.0, sileroStopThreshold))
            self.neuralMinSpeechMs = max(0, neuralMinSpeechMs)
            self.neuralMinOnsetFrames = max(1, neuralMinOnsetFrames)
            self.sileroRMSPreGateThreshold = sileroRMSPreGateThreshold.isFinite
                ? min(1.0, max(0.0, sileroRMSPreGateThreshold))
                : 0.0
            self.minUtterancePeakRMS = minUtterancePeakRMS.isFinite
                ? min(EnvConfig.maxVADPeakRMSThreshold, max(0.0, minUtterancePeakRMS))
                : 0.0
        }

        /// Whether stepped early Smart-Turn probing is active (`0 < earlySmartTurnMinSilenceMs < smartTurnProbeSilenceMs`).
        public var hasEarlySteppedProbe: Bool {
            earlySmartTurnMinSilenceMs > 0 && earlySmartTurnMinSilenceMs < smartTurnProbeSilenceMs
        }

        /// Whether decoupled tentative ASR commit + parallel continuation guard is active
        /// (`smartTurnProbeSilenceMs < smartTurnTentativeCommitMs < smartTurnMaxSilenceMs`).
        public var hasTentativeCommit: Bool {
            smartTurnTentativeCommitMs > smartTurnProbeSilenceMs
                && smartTurnTentativeCommitMs < smartTurnMaxSilenceMs
        }

        /// Effective standard threshold in `[0, 1]` applied from `smartTurnProbeSilenceMs` onward.
        public var effectiveSmartTurnThreshold: Double {
            smartTurnThreshold.isFinite ? min(1.0, max(0.0, smartTurnThreshold)) : 0.50
        }

        /// Effective high-confidence threshold applied during the early stepped zone,
        /// never lower than `effectiveSmartTurnThreshold`.
        public var effectiveEarlySmartTurnThreshold: Double {
            earlySmartTurnThreshold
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
                return HybridVoiceActivityDetector.dBFSToNormalizedRMS(value)
            }
            return min(1.0, max(0.0, value))
        }
    }

    public struct SmartTurnProbeResult: Sendable, Equatable {
        public let probability: Double?
        public let inferenceMs: Double
        public let trailingSilenceMs: Double
        public let decision: String
        public let earlySteppedCommit: Bool

        public init(
            probability: Double?,
            inferenceMs: Double,
            trailingSilenceMs: Double,
            decision: String,
            earlySteppedCommit: Bool = false
        ) {
            self.probability = probability
            self.inferenceMs = inferenceMs
            self.trailingSilenceMs = trailingSilenceMs
            self.decision = decision
            self.earlySteppedCommit = earlySteppedCommit
        }
    }

    /// Observation-only passive Smart-Turn probe evaluated at `240` ms or `320` ms trailing silence.
    /// Strictly telemetry-only — never triggers an early commit or clears the audio buffer.
    public struct SmartTurnShadowProbe: Sendable, Equatable {
        public let milestoneMs: Int
        public let probability: Double?
        public let inferenceMs: Double
        public let trailingSilenceMs: Double

        public init(
            milestoneMs: Int,
            probability: Double?,
            inferenceMs: Double,
            trailingSilenceMs: Double
        ) {
            self.milestoneMs = milestoneMs
            self.probability = probability
            self.inferenceMs = inferenceMs
            self.trailingSilenceMs = trailingSilenceMs
        }
    }

    /// Aggregated passive shadow telemetry (`240` ms / `320` ms) emitted once a silence streak resolves
    /// either by speech resumption (`didResumeAfterShadow == true`) or utterance completion (`didResumeAfterShadow == false`).
    /// Presence of `shadow240ActualMs` / `shadow320ActualMs` distinguishes a probed milestone returning `nil` from an unprobed milestone.
    public struct SmartTurnShadowTelemetry: Sendable, Equatable {
        public let shadow240msProb: Double?
        public let shadow240ActualMs: Double?
        public let shadow240InferMs: Double?
        public let shadow320msProb: Double?
        public let shadow320ActualMs: Double?
        public let shadow320InferMs: Double?
        public let didResumeAfterShadow: Bool

        public init(
            shadow240msProb: Double? = nil,
            shadow240ActualMs: Double? = nil,
            shadow240InferMs: Double? = nil,
            shadow320msProb: Double? = nil,
            shadow320ActualMs: Double? = nil,
            shadow320InferMs: Double? = nil,
            didResumeAfterShadow: Bool = false
        ) {
            self.shadow240msProb = shadow240msProb
            self.shadow240ActualMs = shadow240ActualMs
            self.shadow240InferMs = shadow240InferMs
            self.shadow320msProb = shadow320msProb
            self.shadow320ActualMs = shadow320ActualMs
            self.shadow320InferMs = shadow320InferMs
            self.didResumeAfterShadow = didResumeAfterShadow
        }

        public var hasShadowSample: Bool {
            shadow240ActualMs != nil || shadow320ActualMs != nil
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
        /// Observation-only passive shadow probe run on this frame at `240` ms or `320` ms trailing silence.
        public let smartTurnShadowProbe: SmartTurnShadowProbe?
        /// Resolved shadow telemetry emitted when a shadow-probed silence streak ends via resumption or utterance end.
        public let smartTurnShadowTelemetry: SmartTurnShadowTelemetry?
        /// Actual measured speech endpointing latency in ms when `didEndSpeech == true`
        /// (trailing silence + CoreML Smart-Turn inference time, or accumulated VAD silence).
        public let endpointLatencyMs: Double?
        /// Neural speech probability in `[0, 1]` when a `SpeechActivityDetector` (Silero VAD) evaluated this frame.
        public let speechProbability: Float?
        /// Accumulated speech duration (ms) that was discarded when `shouldClearBuffer == true` for a short burst.
        public let discardedSpeechMs: Double?
        /// Effective minimum speech duration threshold (ms) applied when discarding a short burst.
        public let minSpeechThresholdMs: Int?
        /// Acoustic energy & duration metrics accumulated across speech frames when `didEndSpeech == true`.
        public let utteranceMetrics: SpeechUtteranceMetrics?
        /// `true` when a completed utterance met `minSpeechMs` but was rejected before commit because
        /// `utteranceMetrics.peakRMS < configuration.minUtterancePeakRMS`.
        public let rejectedAsFarField: Bool
        /// `true` when trailing silence reached `smartTurnTentativeCommitMs` while Smart-Turn was still holding
        /// and near-field RMS floor passed: client should commit segment 1's audio to ASR immediately while
        /// keeping the parallel continuation guard active up to `smartTurnMaxSilenceMs`.
        public let shouldTentativeCommit: Bool
        /// `true` when a previously tentatively committed utterance finalized (`didEndSpeech == true`,
        /// `shouldCommit == true`) via Smart-Turn flip, `smartTurnMaxSilenceMs`, `maxTurnSeconds`, or
        /// `forceEndTurn()`: client must promote the tentative commit without sending a duplicate commit.
        public let didPromoteTentativeCommit: Bool
        /// `true` when voiced speech resumed inside the `[smartTurnTentativeCommitMs, smartTurnMaxSilenceMs)`
        /// continuation guard window, starting a new ASR segment for the same logical utterance.
        public let didContinueAfterTentativeCommit: Bool
        /// Trailing silence duration (ms) right before speech resumed when `didContinueAfterTentativeCommit == true`.
        public let tentativeResumePauseMs: Double?
        /// Total sample-counted elapsed time (ms) from the original tentative segment's last voiced frame
        /// through a discarded continuation noise burst (`shouldClearBuffer == true` after tentative commit),
        /// preserving the true speech-end baseline for `continuation_noise_cleared` promotion telemetry.
        public let preservedTentativeEndpointLatencyMs: Double?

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
            smartTurnShadowProbe: SmartTurnShadowProbe? = nil,
            smartTurnShadowTelemetry: SmartTurnShadowTelemetry? = nil,
            endpointLatencyMs: Double? = nil,
            speechProbability: Float? = nil,
            discardedSpeechMs: Double? = nil,
            minSpeechThresholdMs: Int? = nil,
            utteranceMetrics: SpeechUtteranceMetrics? = nil,
            rejectedAsFarField: Bool = false,
            shouldTentativeCommit: Bool = false,
            didPromoteTentativeCommit: Bool = false,
            didContinueAfterTentativeCommit: Bool = false,
            tentativeResumePauseMs: Double? = nil,
            preservedTentativeEndpointLatencyMs: Double? = nil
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
            self.smartTurnShadowProbe = smartTurnShadowProbe
            self.smartTurnShadowTelemetry = smartTurnShadowTelemetry
            self.endpointLatencyMs = endpointLatencyMs
            self.speechProbability = speechProbability
            self.discardedSpeechMs = discardedSpeechMs
            self.minSpeechThresholdMs = minSpeechThresholdMs
            self.utteranceMetrics = utteranceMetrics
            self.rejectedAsFarField = rejectedAsFarField
            self.shouldTentativeCommit = shouldTentativeCommit
            self.didPromoteTentativeCommit = didPromoteTentativeCommit
            self.didContinueAfterTentativeCommit = didContinueAfterTentativeCommit
            self.tentativeResumePauseMs = tentativeResumePauseMs
            self.preservedTentativeEndpointLatencyMs = preservedTentativeEndpointLatencyMs
        }
    }

    public let configuration: Configuration
    public let predictor: (any AcousticTurnPredictor)?
    public let speechDetector: (any SpeechActivityDetector)?

    private let lock = NSLock()
    private var _isSpeaking = false
    private var _speechDurationMs: Double = 0
    private var _trailingSilenceMs: Double = 0
    private var _turnDurationMs: Double = 0
    private var _noiseFloorRMS: Double = 0
    private var _neuralPreGateBypassCount: Int = 0
    /// Tracks whether `speechDetector` has accumulated streaming audio / LSTM state since its last `reset()`.
    private var neuralDetectorDirty: Bool = false
    private var preRollBuffer: [Data] = []
    private var pendingOnsetChunks: [Data] = []
    private var pendingOnsetFrameRMS: [Double] = []
    private var pendingOnsetDurationMs: Double = 0
    private var utterancePeakRMS: Double = 0
    private var utteranceRMSSum: Double = 0
    private var utteranceSpeechFrameCount: Int = 0
    private var turnAudioBuffer: TurnAudioRingBuffer
    private var nextSmartTurnProbeSilenceMs: Double?
    private var streakShadow240Probe: SmartTurnShadowProbe? = nil
    private var streakShadow320Probe: SmartTurnShadowProbe? = nil
    private var _tentativeCommitActive: Bool = false
    private var tentativeGuardPreRoll: [Data] = []
    /// Cumulative sample-counted ms elapsed since the latest tentative segment's original speech end
    /// while evaluating a resumed continuation segment (cleared when a new valid tentative commit starts).
    private var tentativeElapsedSinceSpeechEndMs: Double? = nil

    public var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking
    }

    public var isTentativeCommitActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _tentativeCommitActive
    }

    public var speechDurationMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return _speechDurationMs
    }

    public var trailingSilenceMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return _trailingSilenceMs
    }

    public var turnDurationMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return _turnDurationMs
    }

    public var noiseFloorRMS: Double {
        lock.lock()
        defer { lock.unlock() }
        return _noiseFloorRMS
    }

    /// Number of idle silent frames that safely bypassed CoreML `speechDetector.evaluate` via the cheap RMS pre-gate.
    public var neuralPreGateBypassCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _neuralPreGateBypassCount
    }

    public var preRollCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return preRollBuffer.count
    }

    public var pendingOnsetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingOnsetChunks.count
    }

    public var turnBufferedSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return turnAudioBuffer.sampleCount
    }

    /// Snapshot of speech-frame acoustic metrics for an in-progress utterance, or `nil` when idle.
    public var currentUtteranceMetrics: SpeechUtteranceMetrics? {
        lock.lock()
        defer { lock.unlock() }
        guard _isSpeaking else { return nil }
        return buildUtteranceMetricsLocked()
    }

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
        lock.lock()
        defer { lock.unlock() }
        return effectiveOnsetThresholdLocked()
    }

    /// Adaptive near-field onset RMS floor applied to neural speech onset & dormant wake when
    /// `minUtterancePeakRMS > 0` (`max(noiseFloorRMS * 1.6, min(minUtterancePeakRMS * 0.65, 0.010))`);
    /// returns `0` when `minUtterancePeakRMS == 0`.
    public var effectiveNeuralOnsetRMSFloor: Double {
        lock.lock()
        defer { lock.unlock() }
        return effectiveNeuralOnsetRMSFloorLocked()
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
    /// utterance acoustic metrics, and whether the client should commit or clear the server's input audio buffer.
    public func process(_ pcmData: Data) -> Decision {
        lock.lock()
        defer { lock.unlock() }

        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else {
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: _isSpeaking,
                didStartSpeech: false,
                didEndSpeech: false,
                shouldCommit: false,
                shouldClearBuffer: false,
                chunksToSend: []
            )
        }

        let (rms, _, crestFactor, dBFS) = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let chunkDurationMs = (Double(sampleCount) / Double(configuration.sampleRate)) * 1000.0
        let neuralOnsetFloor = effectiveNeuralOnsetRMSFloorLocked()
        let effectiveIdlePreGateThreshold = max(configuration.sileroRMSPreGateThreshold, neuralOnsetFloor)
        let neuralEval: SpeechActivityEvaluation?
        let bypassedByRMSPreGate: Bool
        if let speechDetector {
            if Self.shouldRunNeuralSpeechDetector(
                rms: rms,
                isSpeaking: _isSpeaking,
                hasPendingOnset: !pendingOnsetChunks.isEmpty,
                preGateThreshold: effectiveIdlePreGateThreshold
            ) {
                neuralDetectorDirty = true
                neuralEval = speechDetector.evaluate(
                    pcm24kMono: pcmData,
                    startThreshold: configuration.sileroStartThreshold,
                    stopThreshold: configuration.sileroStopThreshold,
                    isCurrentlySpeaking: _isSpeaking
                )
                bypassedByRMSPreGate = false
            } else {
                resetNeuralDetectorIfDirtyLocked()
                neuralEval = nil
                bypassedByRMSPreGate = true
                _neuralPreGateBypassCount += 1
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
        var rejectedAsFarField = false
        var shouldTentativeCommit = false
        var didPromoteTentativeCommit = false
        var didContinueAfterTentativeCommit = false
        var tentativeResumePauseMs: Double? = nil
        var preservedTentativeEndpointLatencyMs: Double? = nil
        var discardedSpeechMs: Double? = nil
        var minSpeechThresholdMs: Int? = nil
        var utteranceMetrics: SpeechUtteranceMetrics? = nil
        var chunksToSend: [Data] = []
        var smartTurnProbe: SmartTurnProbeResult? = nil
        var smartTurnShadowProbe: SmartTurnShadowProbe? = nil
        var smartTurnShadowTelemetry: SmartTurnShadowTelemetry? = nil
        let isSpeechFrame: Bool

        if !_isSpeaking {
            let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || crestFactor <= configuration.maxOnsetCrestFactor
            let isQualifiedOnsetFrame: Bool
            if bypassedByRMSPreGate {
                isQualifiedOnsetFrame = false
            } else if let neuralEval {
                isQualifiedOnsetFrame = neuralEval.isSpeech && (neuralOnsetFloor <= 0.0 || rms >= neuralOnsetFloor)
            } else {
                let onsetThreshold = effectiveOnsetThresholdLocked()
                let passesEnergy = rms >= onsetThreshold && rms > 0.0
                isQualifiedOnsetFrame = passesEnergy && passesCrest
            }
            isSpeechFrame = isQualifiedOnsetFrame

            if isQualifiedOnsetFrame {
                pendingOnsetChunks.append(pcmData)
                pendingOnsetFrameRMS.append(rms)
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

                _isSpeaking = true
                didStartSpeech = true
                _speechDurationMs = pendingOnsetDurationMs
                _trailingSilenceMs = 0
                _turnDurationMs = pendingOnsetDurationMs
                utterancePeakRMS = pendingOnsetFrameRMS.max() ?? 0.0
                utteranceRMSSum = pendingOnsetFrameRMS.reduce(0.0, +)
                utteranceSpeechFrameCount = pendingOnsetFrameRMS.count
                nextSmartTurnProbeSilenceMs = initialSmartTurnProbeSilenceMsLocked()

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
                pendingOnsetFrameRMS.removeAll(keepingCapacity: true)
                pendingOnsetDurationMs = 0
            } else {
                // Transient impulse or sub-threshold frame: discard any tentative onset frames
                // back into pre-roll so single-frame keyboard clicks never trigger `didStartSpeech`.
                if !pendingOnsetChunks.isEmpty {
                    for pending in pendingOnsetChunks {
                        appendPreRollLocked(pending)
                    }
                    pendingOnsetChunks.removeAll(keepingCapacity: true)
                    pendingOnsetFrameRMS.removeAll(keepingCapacity: true)
                    pendingOnsetDurationMs = 0
                }
                appendPreRollLocked(pcmData)
                if passesCrest {
                    updateNoiseFloorLocked(with: rms)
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
            _turnDurationMs += chunkDurationMs
            if isSpeechFrame {
                if _trailingSilenceMs > 0 {
                    smartTurnShadowTelemetry = takeStreakShadowTelemetryLocked(didResume: true)
                }
                if _tentativeCommitActive {
                    didContinueAfterTentativeCommit = true
                    tentativeResumePauseMs = _trailingSilenceMs
                    tentativeElapsedSinceSpeechEndMs = _trailingSilenceMs + chunkDurationMs
                    _tentativeCommitActive = false
                    chunksToSend.reserveCapacity(tentativeGuardPreRoll.count + 1)
                    chunksToSend.append(contentsOf: tentativeGuardPreRoll)
                    tentativeGuardPreRoll.removeAll(keepingCapacity: true)
                    // Segment 1 was already committed to ASR; reset segment-level speech duration &
                    // RMS stats so segment 2 is independently validated for minSpeechMs/far-field,
                    // while `_turnDurationMs` and `turnAudioBuffer` remain cumulative across hops.
                    _speechDurationMs = chunkDurationMs
                    utterancePeakRMS = rms
                    utteranceRMSSum = rms
                    utteranceSpeechFrameCount = 1
                } else {
                    if let priorElapsed = tentativeElapsedSinceSpeechEndMs {
                        tentativeElapsedSinceSpeechEndMs = priorElapsed + chunkDurationMs
                    }
                    _speechDurationMs += chunkDurationMs
                    utterancePeakRMS = max(utterancePeakRMS, rms)
                    utteranceRMSSum += rms
                    utteranceSpeechFrameCount += 1
                }
                _trailingSilenceMs = 0
                nextSmartTurnProbeSilenceMs = initialSmartTurnProbeSilenceMsLocked()
                chunksToSend.append(pcmData)
            } else {
                _trailingSilenceMs += chunkDurationMs
                if let priorElapsed = tentativeElapsedSinceSpeechEndMs {
                    tentativeElapsedSinceSpeechEndMs = priorElapsed + chunkDurationMs
                }
                if _tentativeCommitActive {
                    appendTentativeGuardPreRollLocked(pcmData)
                } else {
                    chunksToSend.append(pcmData)
                }
            }
            if predictor != nil {
                turnAudioBuffer.append(pcm16Data: pcmData)
            }
        }

        let epsilon = 1e-6
        let maxTurnMs = configuration.maxTurnSeconds * 1000.0
        let hitMaxTurnLimit = _turnDurationMs + epsilon >= maxTurnMs
        var measuredEndpointLatencyMs: Double? = nil

        func finalizeEndingUtterance(endpointLatency: Double) {
            if smartTurnShadowTelemetry == nil {
                smartTurnShadowTelemetry = takeStreakShadowTelemetryLocked(didResume: false)
            }
            let metrics = buildUtteranceMetricsLocked()
            utteranceMetrics = metrics
            didEndSpeech = true
            measuredEndpointLatencyMs = endpointLatency
            if _tentativeCommitActive {
                didPromoteTentativeCommit = true
                shouldCommit = true
                chunksToSend.removeAll()
            } else if _speechDurationMs < Double(activeMinSpeechMs) {
                shouldClearBuffer = true
                preservedTentativeEndpointLatencyMs = tentativeElapsedSinceSpeechEndMs
                discardedSpeechMs = _speechDurationMs
                minSpeechThresholdMs = activeMinSpeechMs
                chunksToSend.removeAll()
            } else if configuration.minUtterancePeakRMS > 0.0 && metrics.peakRMS < configuration.minUtterancePeakRMS {
                shouldCommit = false
                shouldClearBuffer = true
                preservedTentativeEndpointLatencyMs = tentativeElapsedSinceSpeechEndMs
                rejectedAsFarField = true
                chunksToSend.removeAll()
            } else {
                shouldCommit = true
            }
            resetActiveTurnStateLocked()
        }

        if let predictor {
            if hitMaxTurnLimit {
                finalizeEndingUtterance(endpointLatency: _trailingSilenceMs)
            } else if !isSpeechFrame {
                if _speechDurationMs < Double(activeMinSpeechMs) {
                    if _trailingSilenceMs + epsilon >= Double(configuration.silenceDurationMs) {
                        finalizeEndingUtterance(endpointLatency: _trailingSilenceMs)
                    }
                } else if _trailingSilenceMs + epsilon >= Double(configuration.smartTurnMaxSilenceMs) {
                    let probeTrailingSilenceMs = _trailingSilenceMs
                    finalizeEndingUtterance(endpointLatency: probeTrailingSilenceMs)
                    smartTurnProbe = SmartTurnProbeResult(
                        probability: nil,
                        inferenceMs: 0.0,
                        trailingSilenceMs: probeTrailingSilenceMs,
                        decision: shouldCommit ? "max_silence_commit" : "far_field_rejected",
                        earlySteppedCommit: false
                    )
                } else {
                    let probeTargetMs = nextSmartTurnProbeSilenceMs ?? initialSmartTurnProbeSilenceMsLocked()
                    let passesNearFieldFloor = configuration.minUtterancePeakRMS <= 0.0
                        || utterancePeakRMS >= configuration.minUtterancePeakRMS
                    if _trailingSilenceMs + epsilon >= probeTargetMs {
                        let probeTrailingSilenceMs = _trailingSilenceMs
                        let isEarlySteppedZone = configuration.hasEarlySteppedProbe
                            && (probeTrailingSilenceMs + epsilon < Double(configuration.smartTurnProbeSilenceMs))
                        if isEarlySteppedZone && !passesNearFieldFloor {
                            // Never early-commit or early-clear weak audio in the early..<standard window;
                            // defer to the standard Smart-Turn probe so a quiet start can continue louder.
                            nextSmartTurnProbeSilenceMs = Double(configuration.smartTurnProbeSilenceMs)
                        } else {
                            let effectiveThreshold = isEarlySteppedZone
                                ? configuration.effectiveEarlySmartTurnThreshold
                                : configuration.effectiveSmartTurnThreshold
                            let nextHoldTarget = isEarlySteppedZone
                                ? Double(configuration.smartTurnProbeSilenceMs)
                                : probeTrailingSilenceMs + Double(configuration.smartTurnRecheckIntervalMs)
                            let turnAudio = turnAudioBuffer.snapshot()
                            if let prediction = predictor.predictEndOfTurnWithTiming(pcm24kMono: turnAudio) {
                                if prediction.probability >= effectiveThreshold {
                                    finalizeEndingUtterance(endpointLatency: probeTrailingSilenceMs + prediction.inferenceMs)
                                    smartTurnProbe = SmartTurnProbeResult(
                                        probability: prediction.probability,
                                        inferenceMs: prediction.inferenceMs,
                                        trailingSilenceMs: probeTrailingSilenceMs,
                                        decision: shouldCommit ? "commit" : "far_field_rejected",
                                        earlySteppedCommit: isEarlySteppedZone && shouldCommit
                                    )
                                } else {
                                    smartTurnProbe = SmartTurnProbeResult(
                                        probability: prediction.probability,
                                        inferenceMs: prediction.inferenceMs,
                                        trailingSilenceMs: probeTrailingSilenceMs,
                                        decision: "hold",
                                        earlySteppedCommit: false
                                    )
                                    nextSmartTurnProbeSilenceMs = nextHoldTarget
                                }
                            } else {
                                let hitFallbackSilence = !isEarlySteppedZone
                                    && (probeTrailingSilenceMs + epsilon >= Double(configuration.silenceDurationMs))
                                if hitFallbackSilence {
                                    finalizeEndingUtterance(endpointLatency: probeTrailingSilenceMs)
                                    smartTurnProbe = SmartTurnProbeResult(
                                        probability: nil,
                                        inferenceMs: 0.0,
                                        trailingSilenceMs: probeTrailingSilenceMs,
                                        decision: shouldCommit ? "fallback_commit" : "far_field_rejected",
                                        earlySteppedCommit: false
                                    )
                                } else {
                                    smartTurnProbe = SmartTurnProbeResult(
                                        probability: nil,
                                        inferenceMs: 0.0,
                                        trailingSilenceMs: probeTrailingSilenceMs,
                                        decision: "fallback_hold",
                                        earlySteppedCommit: false
                                    )
                                    nextSmartTurnProbeSilenceMs = nextHoldTarget
                                }
                            }
                        }
                    } else if configuration.smartTurnShadowProbesEnabled, passesNearFieldFloor {
                        // Opt-in observation-only passive shadow probes at 240 ms and 320 ms (strictly below the
                        // first commit probe target). Never triggers a commit or alters VAD state.
                        let initialCommitTargetMs = initialSmartTurnProbeSilenceMsLocked()
                        if _trailingSilenceMs + epsilon < initialCommitTargetMs {
                            let firstMilestone = Configuration.shadowProbeMilestonesMs.first
                            let secondMilestone = Configuration.shadowProbeMilestonesMs.second
                            var milestoneToProbe: Int? = nil
                            if streakShadow320Probe == nil,
                               Double(secondMilestone) + epsilon < initialCommitTargetMs,
                               _trailingSilenceMs + epsilon >= Double(secondMilestone) {
                                milestoneToProbe = secondMilestone
                            } else if streakShadow240Probe == nil,
                                      streakShadow320Probe == nil,
                                      Double(firstMilestone) + epsilon < initialCommitTargetMs,
                                      _trailingSilenceMs + epsilon >= Double(firstMilestone) {
                                milestoneToProbe = firstMilestone
                            }
                            if let milestone = milestoneToProbe {
                                let turnAudio = turnAudioBuffer.snapshot()
                                let prediction = predictor.predictEndOfTurnWithTiming(pcm24kMono: turnAudio)
                                let validProb = prediction.flatMap { $0.probability.isFinite ? $0.probability : nil }
                                let probe = SmartTurnShadowProbe(
                                    milestoneMs: milestone,
                                    probability: validProb,
                                    inferenceMs: prediction?.inferenceMs ?? 0.0,
                                    trailingSilenceMs: _trailingSilenceMs
                                )
                                if milestone == firstMilestone {
                                    streakShadow240Probe = probe
                                } else {
                                    streakShadow320Probe = probe
                                }
                                smartTurnShadowProbe = probe
                            }
                        }
                    }

                    if !didEndSpeech,
                       !_tentativeCommitActive,
                       configuration.hasTentativeCommit,
                       passesNearFieldFloor,
                       _trailingSilenceMs + epsilon >= Double(configuration.smartTurnTentativeCommitMs) {
                        _tentativeCommitActive = true
                        tentativeElapsedSinceSpeechEndMs = nil
                        shouldTentativeCommit = true
                        utteranceMetrics = buildUtteranceMetricsLocked()
                        measuredEndpointLatencyMs = _trailingSilenceMs + (smartTurnProbe?.inferenceMs ?? 0.0)
                    }
                }
            }
        } else {
            let hitSilenceLimit = !isSpeechFrame && _trailingSilenceMs >= Double(configuration.silenceDurationMs)
            if hitSilenceLimit || hitMaxTurnLimit {
                finalizeEndingUtterance(endpointLatency: _trailingSilenceMs)
            }
        }

        return Decision(
            rms: rms,
            dBFS: dBFS,
            crestFactor: crestFactor,
            isSpeechFrame: isSpeechFrame,
            isSpeaking: _isSpeaking,
            didStartSpeech: didStartSpeech,
            didEndSpeech: didEndSpeech,
            shouldCommit: shouldCommit,
            shouldClearBuffer: shouldClearBuffer,
            chunksToSend: chunksToSend,
            smartTurnProbe: smartTurnProbe,
            smartTurnShadowProbe: smartTurnShadowProbe,
            smartTurnShadowTelemetry: smartTurnShadowTelemetry,
            endpointLatencyMs: measuredEndpointLatencyMs,
            speechProbability: speechProbability,
            discardedSpeechMs: discardedSpeechMs,
            minSpeechThresholdMs: minSpeechThresholdMs,
            utteranceMetrics: utteranceMetrics,
            rejectedAsFarField: rejectedAsFarField,
            shouldTentativeCommit: shouldTentativeCommit,
            didPromoteTentativeCommit: didPromoteTentativeCommit,
            didContinueAfterTentativeCommit: didContinueAfterTentativeCommit,
            tentativeResumePauseMs: tentativeResumePauseMs,
            preservedTentativeEndpointLatencyMs: preservedTentativeEndpointLatencyMs
        )
    }

    /// Forces any in-progress utterance to end (for example when the user mutes or stops recording).
    public func forceEndTurn() -> Decision {
        lock.lock()
        defer { lock.unlock() }

        guard _isSpeaking else {
            pendingOnsetChunks.removeAll(keepingCapacity: true)
            pendingOnsetFrameRMS.removeAll(keepingCapacity: true)
            pendingOnsetDurationMs = 0
            resetNeuralDetectorIfDirtyLocked()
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
        let accumulatedSpeechMs = _speechDurationMs
        let wasTentativeActive = _tentativeCommitActive
        let preservedElapsedMs = tentativeElapsedSinceSpeechEndMs
        let metrics = buildUtteranceMetricsLocked()
        let measuredMs = _trailingSilenceMs
        let shadowTelemetry = takeStreakShadowTelemetryLocked(didResume: false)
        resetActiveTurnStateLocked()
        resetNeuralDetectorIfDirtyLocked()

        if wasTentativeActive {
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: false,
                didStartSpeech: false,
                didEndSpeech: true,
                shouldCommit: true,
                shouldClearBuffer: false,
                chunksToSend: [],
                smartTurnShadowTelemetry: shadowTelemetry,
                endpointLatencyMs: measuredMs,
                utteranceMetrics: metrics,
                rejectedAsFarField: false,
                didPromoteTentativeCommit: true
            )
        }

        if accumulatedSpeechMs < Double(minThresholdMs) {
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: false,
                didStartSpeech: false,
                didEndSpeech: true,
                shouldCommit: false,
                shouldClearBuffer: true,
                chunksToSend: [],
                smartTurnShadowTelemetry: shadowTelemetry,
                endpointLatencyMs: measuredMs,
                discardedSpeechMs: accumulatedSpeechMs,
                minSpeechThresholdMs: minThresholdMs,
                utteranceMetrics: metrics,
                rejectedAsFarField: false,
                preservedTentativeEndpointLatencyMs: preservedElapsedMs
            )
        }

        if configuration.minUtterancePeakRMS > 0.0 && metrics.peakRMS < configuration.minUtterancePeakRMS {
            return Decision(
                rms: 0.0,
                dBFS: -120.0,
                crestFactor: 0.0,
                isSpeechFrame: false,
                isSpeaking: false,
                didStartSpeech: false,
                didEndSpeech: true,
                shouldCommit: false,
                shouldClearBuffer: true,
                chunksToSend: [],
                smartTurnShadowTelemetry: shadowTelemetry,
                endpointLatencyMs: measuredMs,
                utteranceMetrics: metrics,
                rejectedAsFarField: true,
                preservedTentativeEndpointLatencyMs: preservedElapsedMs
            )
        }

        return Decision(
            rms: 0.0,
            dBFS: -120.0,
            crestFactor: 0.0,
            isSpeechFrame: false,
            isSpeaking: false,
            didStartSpeech: false,
            didEndSpeech: true,
            shouldCommit: true,
            shouldClearBuffer: false,
            chunksToSend: [],
            smartTurnShadowTelemetry: shadowTelemetry,
            endpointLatencyMs: measuredMs,
            utteranceMetrics: metrics,
            rejectedAsFarField: false
        )
    }

    /// Passive observer for `.serverVAD` (`azure_semantic_vad`) while the WebSocket is `.ready`:
    /// keeps `preRollBuffer` warm and evaluates speech activity via Silero VAD (or energy fallback)
    /// so the 60 s local idle dormancy timer resets during active speech without gating audio sent to Azure.
    @discardableResult
    public func observeStandbyFrame(_ pcmData: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else { return false }

        appendPreRollLocked(pcmData)
        let metrics = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || metrics.crestFactor <= configuration.maxOnsetCrestFactor
        let neuralOnsetFloor = effectiveNeuralOnsetRMSFloorLocked()
        let effectiveIdlePreGateThreshold = max(configuration.sileroRMSPreGateThreshold, neuralOnsetFloor)

        if let speechDetector {
            if !Self.shouldRunNeuralSpeechDetector(
                rms: metrics.rms,
                isSpeaking: false,
                hasPendingOnset: false,
                preGateThreshold: effectiveIdlePreGateThreshold
            ) {
                resetNeuralDetectorIfDirtyLocked()
                _neuralPreGateBypassCount += 1
                if passesCrest {
                    updateNoiseFloorLocked(with: metrics.rms)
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
                let isSpeech = neuralEval.isSpeech && (neuralOnsetFloor <= 0.0 || metrics.rms >= neuralOnsetFloor)
                if !isSpeech && passesCrest {
                    updateNoiseFloorLocked(with: metrics.rms)
                }
                return isSpeech
            }
        }

        let isSpeech = metrics.rms >= effectiveOnsetThresholdLocked() && metrics.rms > 0.0 && passesCrest
        if !isSpeech && passesCrest {
            updateNoiseFloorLocked(with: metrics.rms)
        }
        return isSpeech
    }

    /// Dormant wake-up gate for `.serverVAD` (`azure_semantic_vad`) mode:
    /// evaluates the frame via Silero VAD CoreML (falling back to energy + crest factor).
    /// - On silence / non-speech: rolls `pcmData` into `preRollBuffer` and returns `nil` (stay dormant).
    /// - On speech onset: drains `preRollBuffer + [pcmData]` in chronological order for zero-clipping wake-up.
    public func evaluateDormantWakeFrame(_ pcmData: Data) -> [Data]? {
        lock.lock()
        defer { lock.unlock() }

        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else { return nil }

        let metrics = Self.computeEnergyMetrics(pcm16Data: pcmData)
        let passesCrest = configuration.maxOnsetCrestFactor <= 0.0 || metrics.crestFactor <= configuration.maxOnsetCrestFactor
        let neuralOnsetFloor = effectiveNeuralOnsetRMSFloorLocked()
        let effectiveIdlePreGateThreshold = max(configuration.sileroRMSPreGateThreshold, neuralOnsetFloor)

        let isSpeech: Bool
        if let speechDetector {
            if !Self.shouldRunNeuralSpeechDetector(
                rms: metrics.rms,
                isSpeaking: false,
                hasPendingOnset: false,
                preGateThreshold: effectiveIdlePreGateThreshold
            ) {
                resetNeuralDetectorIfDirtyLocked()
                _neuralPreGateBypassCount += 1
                if passesCrest {
                    updateNoiseFloorLocked(with: metrics.rms)
                }
                appendPreRollLocked(pcmData)
                return nil
            }
            neuralDetectorDirty = true
            if let neuralEval = speechDetector.evaluate(
                pcm24kMono: pcmData,
                startThreshold: configuration.sileroStartThreshold,
                stopThreshold: configuration.sileroStopThreshold,
                isCurrentlySpeaking: false
            ) {
                isSpeech = neuralEval.isSpeech && (neuralOnsetFloor <= 0.0 || metrics.rms >= neuralOnsetFloor)
                if !isSpeech && passesCrest {
                    updateNoiseFloorLocked(with: metrics.rms)
                }
            } else {
                isSpeech = metrics.rms >= effectiveOnsetThresholdLocked() && metrics.rms > 0.0 && passesCrest
                if !isSpeech && passesCrest {
                    updateNoiseFloorLocked(with: metrics.rms)
                }
            }
        } else {
            isSpeech = metrics.rms >= effectiveOnsetThresholdLocked() && metrics.rms > 0.0 && passesCrest
            if !isSpeech && passesCrest {
                updateNoiseFloorLocked(with: metrics.rms)
            }
        }

        guard isSpeech else {
            appendPreRollLocked(pcmData)
            return nil
        }

        var wakeChunks: [Data] = []
        wakeChunks.reserveCapacity(preRollBuffer.count + 1)
        wakeChunks.append(contentsOf: preRollBuffer)
        wakeChunks.append(pcmData)
        preRollBuffer.removeAll(keepingCapacity: true)
        return wakeChunks
    }

    /// Extracts and clears any accumulated passive shadow streak telemetry for the active utterance
    /// (used by explicit `commitAudioBuffer()` before `reset()`).
    public func takeShadowTelemetry(didResume: Bool = false) -> SmartTurnShadowTelemetry? {
        lock.lock()
        defer { lock.unlock() }
        return takeStreakShadowTelemetryLocked(didResume: didResume)
    }

    /// Clears all speaking state, timers, turn audio buffer, noise floor, neural state, and pre-roll frames.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetActiveTurnStateLocked()
        _noiseFloorRMS = 0
        _neuralPreGateBypassCount = 0
        neuralDetectorDirty = false
        preRollBuffer.removeAll(keepingCapacity: false)
        speechDetector?.reset()
    }

    private func initialSmartTurnProbeSilenceMsLocked() -> Double {
        if configuration.hasEarlySteppedProbe {
            return Double(configuration.earlySmartTurnMinSilenceMs)
        }
        return Double(configuration.smartTurnProbeSilenceMs)
    }

    private func effectiveOnsetThresholdLocked() -> Double {
        let staticThreshold = configuration.effectiveStartRMS
        guard configuration.noiseFloorMultiplier > 0 else { return staticThreshold }
        return max(staticThreshold, _noiseFloorRMS * configuration.noiseFloorMultiplier)
    }

    private func effectiveNeuralOnsetRMSFloorLocked() -> Double {
        guard configuration.minUtterancePeakRMS > 0.0 else { return 0.0 }
        let staticFloor = min(configuration.minUtterancePeakRMS * 0.65, 0.010)
        return max(_noiseFloorRMS * 1.6, staticFloor)
    }

    private func buildUtteranceMetricsLocked() -> SpeechUtteranceMetrics {
        let meanRMS = utteranceSpeechFrameCount > 0
            ? (utteranceRMSSum / Double(utteranceSpeechFrameCount))
            : 0.0
        return SpeechUtteranceMetrics(
            peakRMS: utterancePeakRMS,
            meanRMS: meanRMS,
            speechDurationMs: _speechDurationMs,
            frameCount: utteranceSpeechFrameCount
        )
    }

    private func resetNeuralDetectorIfDirtyLocked() {
        guard neuralDetectorDirty else { return }
        speechDetector?.reset()
        neuralDetectorDirty = false
    }

    private func takeStreakShadowTelemetryLocked(didResume: Bool) -> SmartTurnShadowTelemetry? {
        defer { resetStreakShadowStateLocked() }
        guard streakShadow240Probe != nil || streakShadow320Probe != nil else {
            return nil
        }
        return SmartTurnShadowTelemetry(
            shadow240msProb: streakShadow240Probe?.probability,
            shadow240ActualMs: streakShadow240Probe?.trailingSilenceMs,
            shadow240InferMs: streakShadow240Probe?.inferenceMs,
            shadow320msProb: streakShadow320Probe?.probability,
            shadow320ActualMs: streakShadow320Probe?.trailingSilenceMs,
            shadow320InferMs: streakShadow320Probe?.inferenceMs,
            didResumeAfterShadow: didResume
        )
    }

    private func resetStreakShadowStateLocked() {
        streakShadow240Probe = nil
        streakShadow320Probe = nil
    }

    private func resetActiveTurnStateLocked() {
        _isSpeaking = false
        _speechDurationMs = 0
        _trailingSilenceMs = 0
        _turnDurationMs = 0
        utterancePeakRMS = 0
        utteranceRMSSum = 0
        utteranceSpeechFrameCount = 0
        pendingOnsetChunks.removeAll(keepingCapacity: true)
        pendingOnsetFrameRMS.removeAll(keepingCapacity: true)
        pendingOnsetDurationMs = 0
        nextSmartTurnProbeSilenceMs = nil
        _tentativeCommitActive = false
        tentativeGuardPreRoll.removeAll(keepingCapacity: true)
        tentativeElapsedSinceSpeechEndMs = nil
        resetStreakShadowStateLocked()
        turnAudioBuffer.reset()
    }

    private func updateNoiseFloorLocked(with rms: Double) {
        let cap = max(configuration.effectiveStartRMS * 1.5, 0.04)
        let sample = min(max(0.0, rms), cap)
        let alpha = sample < _noiseFloorRMS ? 0.25 : 0.06
        _noiseFloorRMS = _noiseFloorRMS + (sample - _noiseFloorRMS) * alpha
    }

    private func appendPreRollLocked(_ chunk: Data) {
        guard configuration.preRollChunks > 0 else { return }
        preRollBuffer.append(chunk)
        while preRollBuffer.count > configuration.preRollChunks {
            preRollBuffer.removeFirst()
        }
    }

    private func appendTentativeGuardPreRollLocked(_ chunk: Data) {
        guard configuration.preRollChunks > 0 else { return }
        tentativeGuardPreRoll.append(chunk)
        while tentativeGuardPreRoll.count > configuration.preRollChunks {
            tentativeGuardPreRoll.removeFirst()
        }
    }
}

/// Source-compatible alias preserving all existing `ClientEnergyVAD` callers and tests.
public typealias ClientEnergyVAD = HybridVoiceActivityDetector
