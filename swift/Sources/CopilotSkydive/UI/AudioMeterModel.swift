import Combine
import Foundation

/// Dedicated lightweight observable model for real-time audio meter levels (`audioRMS` / `audioPeak`).
/// Isolates high-frequency (up to 60 Hz) microphone level updates out of top-level `AppState` so
/// unrelated SwiftUI views (`DesktopCanvasPanel`, `NarrationCapsulePanel`, `ComposerRootView`, etc.)
/// are never invalidated during live or silent listening.
///
/// Applies a silence deadband (`silenceDeadbandThreshold = 0.005`) and delta quantization so near-zero
/// room silence clamps cleanly to `0.0` with zero redundant `objectWillChange` broadcasts.
@MainActor
public final class AudioMeterModel: ObservableObject {
    public nonisolated static let silenceDeadbandThreshold: Float = 0.005
    public nonisolated static let minPublishDelta: Float = 0.002

    public private(set) var audioRMS: Float
    public private(set) var audioPeak: Float
    public private(set) var publishCount: UInt64 = 0

    public init(audioRMS: Float = 0.0, audioPeak: Float = 0.0) {
        self.audioRMS = Self.quantize(audioRMS)
        self.audioPeak = Self.quantize(audioPeak)
    }

    /// Clamps finite values below `silenceDeadbandThreshold` cleanly to `0.0` and bounds to `[0, 1]`.
    public nonisolated static func quantize(_ raw: Float) -> Float {
        guard raw.isFinite else { return 0.0 }
        let clamped = min(1.0, max(0.0, raw))
        return clamped < silenceDeadbandThreshold ? 0.0 : clamped
    }

    /// Pure deduplication and silence-deadband decision reusable on both audio callback threads
    /// (to avoid spawning redundant `MainActor` tasks during silence) and `MainActor` model updates.
    /// Only `audioRMS` drives SwiftUI views, so `shouldPublish` is gated strictly on `rmsChanged`
    /// (`audioPeak`-only fluctuations never trigger SwiftUI invalidations or `MainActor` hops).
    public nonisolated static func evaluateUpdate(
        previousRMS: Float,
        previousPeak: Float,
        rawRMS: Float,
        rawPeak: Float
    ) -> (shouldPublish: Bool, nextRMS: Float, nextPeak: Float) {
        _ = previousPeak
        let nextRMS = quantize(rawRMS)
        let nextPeak = quantize(rawPeak)

        let rmsChanged: Bool
        if nextRMS == 0.0 && previousRMS == 0.0 {
            rmsChanged = false
        } else if nextRMS == 0.0 || previousRMS == 0.0 {
            rmsChanged = true
        } else {
            rmsChanged = abs(nextRMS - previousRMS) >= minPublishDelta
        }

        return (
            shouldPublish: rmsChanged,
            nextRMS: rmsChanged ? nextRMS : previousRMS,
            nextPeak: nextPeak
        )
    }

    /// Updates `audioRMS` and `audioPeak`, emitting at most one `objectWillChange` broadcast —
    /// strictly when `audioRMS` meaningfully changes. `audioPeak` updates passively without
    /// invalidating SwiftUI observers.
    @discardableResult
    public func update(rms rawRMS: Float, peak rawPeak: Float) -> Bool {
        let decision = Self.evaluateUpdate(
            previousRMS: audioRMS,
            previousPeak: audioPeak,
            rawRMS: rawRMS,
            rawPeak: rawPeak
        )
        guard decision.shouldPublish else {
            audioPeak = decision.nextPeak
            return false
        }
        objectWillChange.send()
        audioRMS = decision.nextRMS
        audioPeak = decision.nextPeak
        publishCount &+= 1
        return true
    }

    @discardableResult
    public func setRMS(_ rawRMS: Float) -> Bool {
        update(rms: rawRMS, peak: audioPeak)
    }

    @discardableResult
    public func setPeak(_ rawPeak: Float) -> Bool {
        update(rms: audioRMS, peak: rawPeak)
    }

    public func reset() {
        _ = update(rms: 0.0, peak: 0.0)
    }
}
