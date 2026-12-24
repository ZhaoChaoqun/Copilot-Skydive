import AppKit
import Foundation

// MARK: - EnvConfig Voice Cue Extension

public extension EnvConfig {
    /// Explicit environment override for `SKYDIVE_VOICE_CUES` (`nil` when unset or blank).
    var voiceCueSoundsEnabledOverride: Bool? {
        guard let raw = self[VoiceCueSoundPlayer.envKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "0", "false", "off", "no", "disabled":
            return false
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return nil
        }
    }

    /// Whether tactile voice audio cues are enabled via environment (`SKYDIVE_VOICE_CUES`, default `true`).
    var voiceCueSoundsEnabled: Bool {
        voiceCueSoundsEnabledOverride ?? true
    }
}

// MARK: - Voice Cue Kind & Timing Metadata

/// Crisp tactile audio cues for voice interaction lifecycle boundaries.
public enum VoiceCueKind: String, CaseIterable, Sendable {
    /// ~80ms ultra-short gentle rising crystalline two-tone chime signaling voice listening start.
    case startListening
    /// ~150ms soft descending two-tone chime signaling normal voice listening stop.
    case stopListening
    /// ~110ms crisp distinct muted double-pulse tap signaling an active interrupt / barge-in.
    case interrupt

    /// Nominal cue duration in milliseconds.
    public var durationMs: Int {
        switch self {
        case .startListening:
            return 80
        case .stopListening:
            return 150
        case .interrupt:
            return 110
        }
    }

    /// Nominal cue duration in seconds.
    public var durationSeconds: TimeInterval {
        Double(durationMs) / 1000.0
    }

    /// Brief visual audio-meter suppression window (seconds) keeping the Blossom audio meter calm
    /// during the cue chime without ever dropping raw PCM16 uplink audio frames.
    public var visualMeterGuardSeconds: TimeInterval {
        switch self {
        case .startListening:
            return 0.090
        case .interrupt:
            return 0.120
        case .stopListening:
            return 0.160
        }
    }

    /// Default acoustic tail margin added after the cue waveform finishes to prevent
    /// speaker reverb from self-triggering local VAD.
    public var defaultEchoGuardTailSeconds: TimeInterval {
        switch self {
        case .startListening, .stopListening:
            return 0.120
        case .interrupt:
            return 0.090
        }
    }

    /// Total recommended post-cue suppression window in seconds (`durationSeconds + tail`).
    public func echoGuardWindowSeconds(extraPadding: TimeInterval? = nil) -> TimeInterval {
        let tail = max(0.0, extraPadding ?? defaultEchoGuardTailSeconds)
        return durationSeconds + tail
    }
}

// MARK: - Pure Clean-Room Waveform Synthesizer & PCM16 WAV Encoder

/// Pure, zero-dependency, in-memory waveform synthesizer producing crisp tactile voice cues
/// as standard 16-bit mono PCM WAV buffers (no external audio resource files required).
public enum VoiceCueSynthesizer {
    public static let defaultSampleRate: Int = 44_100
    public static let wavHeaderSize: Int = 44

    /// Synthesizes deterministic mono Int16 PCM samples for the requested voice cue.
    public static func synthesizeSamples(
        for cue: VoiceCueKind,
        sampleRate rawSampleRate: Int = defaultSampleRate
    ) -> [Int16] {
        let sampleRate = max(8_000, rawSampleRate)
        let totalSamples = max(1, Int((cue.durationSeconds * Double(sampleRate)).rounded()))
        var floatSamples = [Double](repeating: 0.0, count: totalSamples)

        switch cue {
        case .startListening:
            // Ultra-short (~80ms) gentle rising crystalline two-tone chime (D5 587.33 Hz -> A5 880.0 Hz).
            addChimeTone(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.000,
                duration: 0.044,
                fundamentalHz: 587.33,
                harmonics: [(1.0, 1.0), (2.0, 0.24), (3.0, 0.07)],
                attackSeconds: 0.004,
                decayRate: 48.0,
                gain: 0.17
            )
            addChimeTone(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.030,
                duration: 0.050,
                fundamentalHz: 880.00,
                harmonics: [(1.0, 1.0), (2.0, 0.26), (3.0, 0.08)],
                attackSeconds: 0.004,
                decayRate: 44.0,
                gain: 0.19
            )

        case .stopListening:
            // Soft descending two-tone chime (G5 783.99 Hz -> C5 523.25 Hz) with warm decay.
            addChimeTone(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.000,
                duration: 0.084,
                fundamentalHz: 783.99,
                harmonics: [(1.0, 1.0), (2.0, 0.22), (3.0, 0.05)],
                attackSeconds: 0.007,
                decayRate: 26.0,
                gain: 0.23
            )
            addChimeTone(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.056,
                duration: 0.094,
                fundamentalHz: 523.25,
                harmonics: [(1.0, 1.0), (2.0, 0.18), (3.0, 0.04)],
                attackSeconds: 0.007,
                decayRate: 24.0,
                gain: 0.22
            )

        case .interrupt:
            // Crisp muted percussive double-pulse tap with pitch-dropped woody body and clear inter-pulse valley.
            addMutedTapPulse(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.000,
                duration: 0.032,
                startHz: 340.0,
                endHz: 215.0,
                attackSeconds: 0.002,
                decayRate: 115.0,
                gain: 0.29
            )
            addMutedTapPulse(
                into: &floatSamples,
                sampleRate: sampleRate,
                startTime: 0.050,
                duration: 0.056,
                startHz: 285.0,
                endHz: 185.0,
                attackSeconds: 0.002,
                decayRate: 88.0,
                gain: 0.25
            )
        }

        applyEdgeFade(to: &floatSamples, sampleRate: sampleRate, fadeSeconds: 0.0025)

        return floatSamples.map { sample in
            let clamped = max(-0.98, min(0.98, sample))
            return Int16(clamping: Int((clamped * 32_767.0).rounded()))
        }
    }

    /// Encodes mono or multi-channel Int16 PCM samples into a canonical RIFF/WAVE container.
    public static func encodePCM16WAV(
        samples: [Int16],
        sampleRate rawSampleRate: Int = defaultSampleRate,
        channels rawChannels: Int = 1
    ) -> Data {
        let sampleRate = UInt32(max(8_000, rawSampleRate))
        let channels = UInt16(max(1, min(8, rawChannels)))
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataByteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        let riffChunkSize: UInt32 = 36 + dataByteCount

        var data = Data(capacity: wavHeaderSize + Int(dataByteCount))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &data)         // Subchunk1Size (PCM)
        appendLittleEndian(UInt16(1), to: &data)          // AudioFormat = 1 (PCM)
        appendLittleEndian(channels, to: &data)
        appendLittleEndian(sampleRate, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(bitsPerSample, to: &data)

        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataByteCount, to: &data)

        for sample in samples {
            appendLittleEndian(sample, to: &data)
        }
        return data
    }

    /// Synthesizes and encodes a complete in-memory WAV buffer for `cue`.
    public static func synthesizeWAV(
        for cue: VoiceCueKind,
        sampleRate: Int = defaultSampleRate
    ) -> Data {
        let samples = synthesizeSamples(for: cue, sampleRate: sampleRate)
        return encodePCM16WAV(samples: samples, sampleRate: sampleRate, channels: 1)
    }

    // MARK: - Private Synthesis Primitives

    private static func addChimeTone(
        into buffer: inout [Double],
        sampleRate: Int,
        startTime: Double,
        duration: Double,
        fundamentalHz: Double,
        harmonics: [(ratio: Double, weight: Double)],
        attackSeconds: Double,
        decayRate: Double,
        gain: Double
    ) {
        let sr = Double(sampleRate)
        let startIndex = max(0, Int((startTime * sr).rounded()))
        let endIndex = min(buffer.count, Int(((startTime + duration) * sr).rounded()))
        guard startIndex < endIndex else { return }

        let totalNorm = max(1e-6, harmonics.reduce(0.0) { $0 + abs($1.weight) })
        let safeAttack = max(0.001, attackSeconds)
        let releaseSeconds = max(0.008, duration * 0.22)

        for idx in startIndex..<endIndex {
            let localTime = Double(idx - startIndex) / sr
            let remaining = max(0.0, duration - localTime)

            let attackEnv: Double = localTime < safeAttack
                ? 0.5 * (1.0 - cos(.pi * (localTime / safeAttack)))
                : 1.0
            let releaseEnv: Double = remaining < releaseSeconds
                ? 0.5 * (1.0 - cos(.pi * (remaining / releaseSeconds)))
                : 1.0
            let decayEnv = exp(-decayRate * localTime)
            let env = attackEnv * releaseEnv * decayEnv

            var sample = 0.0
            for (ratio, weight) in harmonics {
                let harmonicDecay = ratio > 1.0 ? exp(-decayRate * 0.45 * (ratio - 1.0) * localTime) : 1.0
                sample += weight * harmonicDecay * sin(2.0 * .pi * fundamentalHz * ratio * localTime)
            }
            buffer[idx] += gain * env * (sample / totalNorm)
        }
    }

    private static func addMutedTapPulse(
        into buffer: inout [Double],
        sampleRate: Int,
        startTime: Double,
        duration: Double,
        startHz: Double,
        endHz: Double,
        attackSeconds: Double,
        decayRate: Double,
        gain: Double
    ) {
        let sr = Double(sampleRate)
        let startIndex = max(0, Int((startTime * sr).rounded()))
        let endIndex = min(buffer.count, Int(((startTime + duration) * sr).rounded()))
        guard startIndex < endIndex else { return }

        let safeAttack = max(0.001, attackSeconds)
        let releaseSeconds = max(0.004, duration * 0.25)
        var phase = 0.0

        for idx in startIndex..<endIndex {
            let localTime = Double(idx - startIndex) / sr
            let remaining = max(0.0, duration - localTime)
            let progress = min(1.0, localTime / max(1e-6, duration))

            // Smooth downward pitch drop produces a tactile damped tap distinct from tonal chimes.
            let instantHz = startHz + (endHz - startHz) * (1.0 - exp(-5.0 * progress))
            phase += (2.0 * .pi * instantHz) / sr

            let attackEnv: Double = localTime < safeAttack
                ? 0.5 * (1.0 - cos(.pi * (localTime / safeAttack)))
                : 1.0
            let releaseEnv: Double = remaining < releaseSeconds
                ? 0.5 * (1.0 - cos(.pi * (remaining / releaseSeconds)))
                : 1.0
            let env = attackEnv * releaseEnv * exp(-decayRate * localTime)

            let body = sin(phase) + 0.22 * sin(phase * 2.0)
            buffer[idx] += gain * env * (body / 1.22)
        }
    }

    private static func applyEdgeFade(to buffer: inout [Double], sampleRate: Int, fadeSeconds: Double) {
        guard !buffer.isEmpty else { return }
        let fadeSamples = min(buffer.count / 2, max(1, Int((fadeSeconds * Double(sampleRate)).rounded())))
        for i in 0..<fadeSamples {
            let factor = 0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeSamples)))
            buffer[i] *= factor
            buffer[buffer.count - 1 - i] *= factor
        }
        buffer[0] = 0.0
        buffer[buffer.count - 1] = 0.0
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Background Serial NSSound Retainer (Zero MainActor Stall, Zero Persistent AVAudioEngine)

private final class BackgroundSoundRetainer: NSObject, NSSoundDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private var activeSound: NSSound?

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    /// Must be invoked exclusively on `queue`.
    func playOnQueue(wavData: Data, volume: Float) -> Bool {
        activeSound?.delegate = nil
        activeSound?.stop()
        activeSound = nil

        guard let sound = NSSound(data: wavData) else { return false }
        sound.volume = max(0.0, min(1.0, volume))
        sound.delegate = self
        activeSound = sound
        guard sound.play() else {
            sound.delegate = nil
            activeSound = nil
            return false
        }
        return true
    }

    /// Must be invoked exclusively on `queue`.
    func stopOnQueue() {
        activeSound?.delegate = nil
        activeSound?.stop()
        activeSound = nil
    }

    func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        _ = flag
        queue.async { [weak self] in
            guard let self else { return }
            if self.activeSound === sound {
                self.activeSound = nil
            }
        }
    }
}

// MARK: - VoiceCueSoundPlayer

/// Lightweight, non-blocking one-shot voice cue player backed by pre-synthesized in-memory WAV buffers
/// and AppKit `NSSound(data:)` executed on a dedicated serial background `DispatchQueue` (never stalls
/// `@MainActor` during Bluetooth A2DP→HFP route switches and never keeps an `AVAudioEngine` graph alive).
public final class VoiceCueSoundPlayer: @unchecked Sendable {
    public static let envKey = "SKYDIVE_VOICE_CUES"
    public static let userDefaultsKey = "CopilotSkydive.VoiceCueSoundsEnabled"
    public static let shared = VoiceCueSoundPlayer()

    public typealias PlaybackHandler = @Sendable (VoiceCueKind, Data) -> Bool
    public typealias Clock = @Sendable () -> CFAbsoluteTime

    private let lock = NSLock()
    private let userDefaults: UserDefaults
    private let prebuiltWAVs: [VoiceCueKind: Data]
    private let playbackQueue: DispatchQueue
    private let retainer: BackgroundSoundRetainer
    private let playbackHandler: PlaybackHandler?
    private let clock: Clock
    private let echoGuardPaddingSeconds: TimeInterval?
    private let volume: Float

    private var _isEnabled: Bool
    private var _playbackGeneration: UInt64 = 0
    private var _lastCuePlayedAt: CFAbsoluteTime?
    private var _lastCueKind: VoiceCueKind?
    private var _echoGuardUntil: CFAbsoluteTime?
    private var _visualMeterGuardStartedAt: CFAbsoluteTime?
    private var _visualMeterGuardUntil: CFAbsoluteTime?

    public init(
        config: EnvConfig = .shared,
        userDefaults: UserDefaults = .standard,
        sampleRate: Int = VoiceCueSynthesizer.defaultSampleRate,
        volume: Float = 0.85,
        echoGuardPaddingSeconds: TimeInterval? = nil,
        playbackQueue: DispatchQueue? = nil,
        clock: @escaping Clock = { CFAbsoluteTimeGetCurrent() },
        playbackHandler: PlaybackHandler? = nil
    ) {
        let queue = playbackQueue ?? DispatchQueue(
            label: "com.copilot.skydive.voicecue.playback",
            qos: .userInitiated
        )
        self.userDefaults = userDefaults
        self.volume = max(0.0, min(1.0, volume))
        self.echoGuardPaddingSeconds = echoGuardPaddingSeconds
        self.playbackQueue = queue
        self.retainer = BackgroundSoundRetainer(queue: queue)
        self.clock = clock
        self.playbackHandler = playbackHandler
        self._isEnabled = Self.resolveInitialEnabled(config: config, userDefaults: userDefaults)

        var built: [VoiceCueKind: Data] = [:]
        for kind in VoiceCueKind.allCases {
            built[kind] = VoiceCueSynthesizer.synthesizeWAV(for: kind, sampleRate: sampleRate)
        }
        self.prebuiltWAVs = built
    }

    /// Resolves initial enabled state with precedence: explicit `SKYDIVE_VOICE_CUES` env override >
    /// persisted `UserDefaults` preference > default enabled (`true`).
    public static func resolveInitialEnabled(
        config: EnvConfig = .shared,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        if let envOverride = config.voiceCueSoundsEnabledOverride {
            return envOverride
        }
        if let saved = userDefaults.object(forKey: userDefaultsKey) as? Bool {
            return saved
        }
        return true
    }

    /// Whether cue playback is currently enabled.
    public var isEnabled: Bool {
        lock.withLock { _isEnabled }
    }

    /// Enables or disables tactile voice cues, persists the preference to `UserDefaults`,
    /// and invalidates any queued playback generation when disabling.
    public func setEnabled(_ enabled: Bool) {
        let shouldStopActiveSound: Bool = lock.withLock {
            _isEnabled = enabled
            if !enabled {
                _playbackGeneration &+= 1
                _visualMeterGuardStartedAt = nil
                _visualMeterGuardUntil = nil
                return true
            }
            return false
        }
        userDefaults.set(enabled, forKey: Self.userDefaultsKey)
        if shouldStopActiveSound {
            let soundRetainer = retainer
            playbackQueue.async {
                soundRetainer.stopOnQueue()
            }
        }
    }

    /// Timestamp (`CFAbsoluteTime`) of the most recent cue that actually started playback, or `nil`.
    public var lastCuePlayedAt: CFAbsoluteTime? {
        lock.withLock { _lastCuePlayedAt }
    }

    /// Most recent cue kind that actually started playback, or `nil`.
    public var lastCueKind: VoiceCueKind? {
        lock.withLock { _lastCueKind }
    }

    /// Timestamp (`CFAbsoluteTime`) at which the active post-cue VAD suppression window expires.
    public var echoGuardUntil: CFAbsoluteTime? {
        lock.withLock { _echoGuardUntil }
    }

    /// Returns the pre-synthesized in-memory WAV buffer for `cue`.
    public func wavData(for cue: VoiceCueKind) -> Data {
        prebuiltWAVs[cue] ?? VoiceCueSynthesizer.synthesizeWAV(for: cue)
    }

    /// Enqueues `cue` onto the dedicated serial background playback queue without blocking the caller
    /// or `@MainActor`. Enforces strict latest-wins ordering via a monotonic `playbackGeneration`,
    /// synchronously pre-arms the brief visual meter guard (rolling back cleanly if playback fails),
    /// and arms the post-cue echo-guard window once playback actually starts and succeeds.
    /// Returns `true` when playback was accepted for dispatch; returns `false` when cues are disabled.
    @discardableResult
    public func play(_ cue: VoiceCueKind, at timestamp: CFAbsoluteTime? = nil) -> Bool {
        let preArmNow = timestamp ?? clock()
        let accepted: (generation: UInt64, prevMeterStart: CFAbsoluteTime?, prevMeterUntil: CFAbsoluteTime?)? = lock.withLock {
            guard _isEnabled else { return nil }
            _playbackGeneration &+= 1
            let prevStart = _visualMeterGuardStartedAt
            let prevUntil = _visualMeterGuardUntil
            _visualMeterGuardStartedAt = preArmNow
            _visualMeterGuardUntil = preArmNow + cue.visualMeterGuardSeconds
            return (_playbackGeneration, prevStart, prevUntil)
        }
        guard let accepted else {
            return false
        }
        let generation = accepted.generation
        let prevMeterStart = accepted.prevMeterStart
        let prevMeterUntil = accepted.prevMeterUntil

        let wavData = self.wavData(for: cue)
        let targetVolume = self.volume
        let customHandler = self.playbackHandler
        let soundRetainer = self.retainer

        playbackQueue.async { [weak self] in
            guard let self else { return }
            guard self.isGenerationCurrent(generation) else { return }

            let didStart: Bool
            if let customHandler {
                didStart = customHandler(cue, wavData)
            } else {
                didStart = soundRetainer.playOnQueue(wavData: wavData, volume: targetVolume)
            }

            guard didStart else {
                self.rollbackVisualMeterGuardIfCurrent(
                    generation: generation,
                    previousStart: prevMeterStart,
                    previousUntil: prevMeterUntil
                )
                return
            }

            let startedAt = timestamp ?? self.clock()
            let stillCurrent = self.armEchoGuardIfCurrent(
                generation: generation,
                cue: cue,
                startedAt: startedAt
            )
            if !stillCurrent && customHandler == nil {
                soundRetainer.stopOnQueue()
            }
        }
        return true
    }

    /// Waits for all currently queued playback operations on the serial playback queue to finish.
    internal func waitForPendingPlayback() {
        playbackQueue.sync {}
    }

    /// Returns `true` during the brief visual meter guard window (`~90ms` for `.startListening`)
    /// so the Blossom audio meter renders `0` instead of bouncing on speaker chime audio, while
    /// never dropping raw PCM16 frames sent to ASR/VAD.
    public func isWithinVisualMeterGuardWindow(now: CFAbsoluteTime? = nil) -> Bool {
        let t = now ?? clock()
        return lock.withLock {
            guard let started = _visualMeterGuardStartedAt, let until = _visualMeterGuardUntil else {
                return false
            }
            return t >= started && t < until
        }
    }

    /// Returns `true` while `now` falls inside `[lastCuePlayedAt, echoGuardUntil)` so local VAD
    /// can suppress speaker-echo self-triggering right after a voice cue plays.
    public func isWithinEchoGuardWindow(now: CFAbsoluteTime? = nil) -> Bool {
        let t = now ?? clock()
        return lock.withLock {
            guard let started = _lastCuePlayedAt, let until = _echoGuardUntil else {
                return false
            }
            return t >= started && t < until
        }
    }

    /// Remaining suppression time in seconds at `now`, or `0` when outside the echo-guard window.
    public func remainingEchoGuardSeconds(now: CFAbsoluteTime? = nil) -> TimeInterval {
        let t = now ?? clock()
        return lock.withLock {
            guard let started = _lastCuePlayedAt, let until = _echoGuardUntil, t >= started else {
                return 0.0
            }
            return max(0.0, until - t)
        }
    }

    /// Clears recorded echo-guard and visual-meter-guard timestamps.
    public func resetEchoGuard() {
        lock.withLock {
            _lastCuePlayedAt = nil
            _lastCueKind = nil
            _echoGuardUntil = nil
            _visualMeterGuardStartedAt = nil
            _visualMeterGuardUntil = nil
        }
    }

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        lock.withLock {
            _isEnabled && _playbackGeneration == generation
        }
    }

    private func rollbackVisualMeterGuardIfCurrent(
        generation: UInt64,
        previousStart: CFAbsoluteTime?,
        previousUntil: CFAbsoluteTime?
    ) {
        lock.withLock {
            guard _playbackGeneration == generation else { return }
            _visualMeterGuardStartedAt = previousStart
            _visualMeterGuardUntil = previousUntil
        }
    }

    private func armEchoGuardIfCurrent(
        generation: UInt64,
        cue: VoiceCueKind,
        startedAt: CFAbsoluteTime
    ) -> Bool {
        lock.withLock {
            guard _isEnabled && _playbackGeneration == generation else {
                return false
            }
            let newUntil = startedAt + cue.echoGuardWindowSeconds(extraPadding: echoGuardPaddingSeconds)
            if let prevStart = _lastCuePlayedAt,
               let prevUntil = _echoGuardUntil,
               startedAt >= prevStart,
               prevUntil > newUntil {
                _echoGuardUntil = prevUntil
            } else {
                _echoGuardUntil = newUntil
            }
            _lastCuePlayedAt = startedAt
            _lastCueKind = cue
            _visualMeterGuardStartedAt = startedAt
            _visualMeterGuardUntil = startedAt + cue.visualMeterGuardSeconds
            return true
        }
    }
}
