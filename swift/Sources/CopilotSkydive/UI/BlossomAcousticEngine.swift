import Foundation

/// A deterministic, value-semantic envelope bank. Time is in seconds and phase in radians.
public struct BlossomAcousticEngine: Sendable {
    /// Hardware microphone noise-floor deadband shared by acoustic envelopes and frame pacing.
    public static let noiseFloor: Float = 0.004

    public private(set) var outerRimEnergy = 0.0
    public private(set) var specularEnergy = 0.0
    public private(set) var interiorSwirlEnergy = 0.0
    public private(set) var integratedPhase = 0.0

    public init() {}

    /// The pacer uses the same gate as the envelopes. A quiet interruption can
    /// reach the meter before the voice activity flag changes during work.
    static func targetLevel(
        voiceLevel: Float, isVoiceActive: Bool, isWorking: Bool, isMuted: Bool, isDormant: Bool
    ) -> Double {
        guard !isMuted, !isDormant, isVoiceActive || isWorking,
              voiceLevel.isFinite, voiceLevel > noiseFloor else { return 0 }
        let floor = Double(noiseFloor)
        let normalized = (min(1, Double(voiceLevel)) - floor) / (1 - floor)
        let level = sqrt(max(0, normalized))
        return isWorking ? 0.36 * level : level
    }

    /// Hold the supplied sample over the elapsed interval. The caller omits
    /// paused time so waking from a stopped display link never skips ahead.
    public mutating func step(
        dt: Double,
        voiceLevel: Float,
        isVoiceActive: Bool,
        isWorking: Bool,
        isMuted: Bool = false,
        isDormant: Bool = false,
        reduceMotion: Bool = false
    ) {
        guard !isMuted, !isDormant else {
            // These states can stop drawing immediately, without a release tail.
            outerRimEnergy = 0
            specularEnergy = 0
            interiorSwirlEnergy = 0
            return
        }
        guard dt.isFinite, dt > 0 else { return }
        let level = Self.targetLevel(
            voiceLevel: voiceLevel, isVoiceActive: isVoiceActive, isWorking: isWorking,
            isMuted: isMuted, isDormant: isDormant
        )
        Self.follow(&outerRimEnergy, level, dt, attack: 0.030, release: 0.130)
        Self.follow(&specularEnergy, level, dt, attack: 0.025, release: 0.220)
        let swirlArea = Self.follow(&interiorSwirlEnergy, level, dt, attack: 0.080, release: 0.340)

        guard !reduceMotion else { return }
        let baseSpeed = isWorking ? 1.55 : 0.38
        integratedPhase += baseSpeed * dt + 2.8 * swirlArea
    }

    /// For dy/dt = (target - y)/tau, the exact integral of y is
    /// target * dt - tau * deltaY. Using this instead of the end sample
    /// keeps phase as well as intensity invariant under frame subdivision.
    @discardableResult
    private static func follow(
        _ energy: inout Double, _ target: Double, _ dt: Double, attack: Double, release: Double
    ) -> Double {
        let tau = target > energy ? attack : release
        let delta = (energy - target) * expm1(-dt / tau)
        energy += delta
        return max(0, target * dt - tau * delta)
    }
}
