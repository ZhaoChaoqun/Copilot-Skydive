import SwiftUI

// MARK: - Pure Testable Ink-Flow Dissolve Curve

/// Immutable snapshot of a single submitted text string animating out of the composer.
public struct SubmittedInkSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let submittedAt: Date
    /// Optional composer capsule width captured at submission time so the ink dissolve renders at
    /// full caption width even while the HUD morphs from Composing to the 68pt Blossom.
    public let sourceWidth: CGFloat?

    public init(
        id: UUID = UUID(),
        text: String,
        submittedAt: Date = Date(),
        sourceWidth: CGFloat? = nil
    ) {
        self.id = id
        self.text = text
        self.submittedAt = submittedAt
        self.sourceWidth = sourceWidth
    }
}

/// Deterministic animation state for one frame of the submitted-text ink-flow dissolve transition.
public struct SubmittedInkFrame: Equatable, Sendable {
    /// Normalized animation progress in `0...1`.
    public let progress: Double
    /// Rendered text opacity (`1.0 -> 0.0`).
    public let opacity: Double
    /// Vertical drift offset in points (`0 -> -18pt` upward; `0` when `reduceMotion` is enabled).
    public let offsetY: CGFloat
    /// Soft Gaussian dissolve blur radius in points (`0 -> 8pt`; `0` when `reduceMotion` is enabled).
    public let blurRadius: CGFloat
    /// Subtle ink contraction scale (`1.0 -> 0.96`; `1.0` when `reduceMotion` is enabled).
    public let scale: CGFloat
    /// `true` once the transition has finished and the overlay should unmount for guaranteed 0 FPS idle.
    public let isFinished: Bool

    public init(
        progress: Double,
        opacity: Double,
        offsetY: CGFloat,
        blurRadius: CGFloat,
        scale: CGFloat,
        isFinished: Bool
    ) {
        self.progress = progress
        self.opacity = opacity
        self.offsetY = offsetY
        self.blurRadius = blurRadius
        self.scale = scale
        self.isFinished = isFinished
    }
}

/// Pure, deterministic timing & interpolation evaluator for the submitted-text ink-flow transition.
/// - Normal motion: crisp 280ms upward drift (`0 -> -18pt`), soft-blur ink dissolve (`0 -> 8pt`),
///   subtle contraction (`1.0 -> 0.96`), and smooth opacity fade (`1.0 -> 0.0`).
/// - Reduce Motion: degrades cleanly to a 120ms opacity fade with zero drift, zero blur, and unit scale.
public enum SubmittedInkCurve {
    public static let defaultDuration: TimeInterval = 0.280
    public static let reduceMotionDuration: TimeInterval = 0.120
    public static let maxUpwardDriftPoints: CGFloat = 18.0
    public static let maxBlurRadius: CGFloat = 8.0
    public static let minScale: CGFloat = 0.96

    /// Resolves the effective transition duration honoring `reduceMotion` (capped at `120ms`).
    public static func effectiveDuration(
        duration: TimeInterval = defaultDuration,
        reduceMotion: Bool
    ) -> TimeInterval {
        guard duration.isFinite, duration > 0 else { return 0.0 }
        return reduceMotion ? min(duration, reduceMotionDuration) : duration
    }

    /// Evaluates the exact frame parameters at `elapsed` seconds since submission.
    public static func evaluate(
        elapsed: TimeInterval,
        duration: TimeInterval = defaultDuration,
        reduceMotion: Bool = false
    ) -> SubmittedInkFrame {
        let activeDuration = effectiveDuration(duration: duration, reduceMotion: reduceMotion)

        // Fail closed to finished (0 FPS unmount) on non-finite elapsed time or non-positive duration.
        guard elapsed.isFinite, activeDuration > 0 else {
            return SubmittedInkFrame(
                progress: 1.0,
                opacity: 0.0,
                offsetY: reduceMotion ? 0.0 : -maxUpwardDriftPoints,
                blurRadius: reduceMotion ? 0.0 : maxBlurRadius,
                scale: reduceMotion ? 1.0 : minScale,
                isFinished: true
            )
        }

        if elapsed <= 0 {
            return SubmittedInkFrame(
                progress: 0.0,
                opacity: 1.0,
                offsetY: 0.0,
                blurRadius: 0.0,
                scale: 1.0,
                isFinished: false
            )
        }

        if elapsed >= activeDuration {
            return SubmittedInkFrame(
                progress: 1.0,
                opacity: 0.0,
                offsetY: reduceMotion ? 0.0 : -maxUpwardDriftPoints,
                blurRadius: reduceMotion ? 0.0 : maxBlurRadius,
                scale: reduceMotion ? 1.0 : minScale,
                isFinished: true
            )
        }

        let p = max(0.0, min(1.0, elapsed / activeDuration))

        if reduceMotion {
            return SubmittedInkFrame(
                progress: p,
                opacity: 1.0 - p,
                offsetY: 0.0,
                blurRadius: 0.0,
                scale: 1.0,
                isFinished: false
            )
        }

        // Ease-out cubic upward lift gives crisp immediate responsiveness right on Enter.
        let inv = 1.0 - p
        let lift = 1.0 - (inv * inv * inv)
        let offsetY = -maxUpwardDriftPoints * CGFloat(lift)

        // Progressive ink vapor blur keeps characters briefly legible before dissolving softly.
        let blurRadius = maxBlurRadius * CGFloat(pow(p, 1.35))

        // Monotonic dissolve opacity reaching exactly 0.0 at completion.
        let opacity = pow(inv, 1.4)

        let scale = 1.0 - (1.0 - minScale) * CGFloat(lift)

        return SubmittedInkFrame(
            progress: p,
            opacity: opacity,
            offsetY: offsetY,
            blurRadius: blurRadius,
            scale: scale,
            isFinished: false
        )
    }
}

// MARK: - Zero-FPS-Idle SwiftUI SubmittedInkOverlay

/// Pure SwiftUI overlay playing a one-shot 280ms upward-drifting ink-flow dissolve (or 120ms fade
/// under Reduce Motion) for submitted composer text. Unmounts its `TimelineView` completely once
/// finished so idle rendering stays strictly at 0 FPS with zero hit-testing interference.
public struct SubmittedInkOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public let snapshot: SubmittedInkSnapshot?
    public let font: Font
    public let duration: TimeInterval
    public let lineLimit: Int
    public let alignment: Alignment
    public let onComplete: ((UUID) -> Void)?

    @State private var completedSnapshotID: UUID?

    public init(
        snapshot: SubmittedInkSnapshot?,
        font: Font = .system(size: 13.5, weight: .regular),
        duration: TimeInterval = SubmittedInkCurve.defaultDuration,
        lineLimit: Int = 4,
        alignment: Alignment = .leading,
        onComplete: ((UUID) -> Void)? = nil
    ) {
        self.snapshot = snapshot
        self.font = font
        self.duration = duration
        self.lineLimit = max(1, lineLimit)
        self.alignment = alignment
        self.onComplete = onComplete
    }

    private var activeSnapshot: SubmittedInkSnapshot? {
        guard let snapshot,
              snapshot.id != completedSnapshotID,
              !snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return snapshot
    }

    public var body: some View {
        ZStack(alignment: alignment) {
            if let active = activeSnapshot {
                TimelineView(.animation(minimumInterval: nil, paused: false)) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(active.submittedAt)
                    let frame = SubmittedInkCurve.evaluate(
                        elapsed: elapsed,
                        duration: duration,
                        reduceMotion: reduceMotion
                    )
                    if !frame.isFinished {
                        renderedInkText(active.text, frame: frame)
                    }
                }
                .task(id: "\(active.id.uuidString)-\(reduceMotion)") {
                    let activeDuration = SubmittedInkCurve.effectiveDuration(
                        duration: duration,
                        reduceMotion: reduceMotion
                    )
                    let alreadyElapsed = max(0.0, Date().timeIntervalSince(active.submittedAt))
                    let remaining = max(0.0, activeDuration - alreadyElapsed)
                    if remaining > 0 {
                        let nanos = UInt64(((remaining + 0.015) * 1_000_000_000.0).rounded())
                        try? await Task.sleep(nanoseconds: nanos)
                    }
                    guard !Task.isCancelled else { return }
                    completedSnapshotID = active.id
                    onComplete?(active.id)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func renderedInkText(_ text: String, frame: SubmittedInkFrame) -> some View {
        let palette = GlassPalette(colorScheme)
        Text(text)
            .font(font)
            .foregroundStyle(palette.primaryText)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(frame.scale, anchor: .leading)
            .offset(y: frame.offsetY)
            .blur(radius: frame.blurRadius)
            .shadow(
                color: reduceMotion ? .clear : palette.accentBlue.opacity(0.22 * frame.opacity),
                radius: reduceMotion ? 0 : 4.0 * CGFloat(frame.progress),
                x: 0,
                y: 0
            )
            .opacity(frame.opacity)
    }
}

// MARK: - Convenient View Modifier

public struct SubmittedInkOverlayModifier: ViewModifier {
    public let snapshot: SubmittedInkSnapshot?
    public let font: Font
    public let duration: TimeInterval
    public let lineLimit: Int
    public let alignment: Alignment
    public let onComplete: ((UUID) -> Void)?

    public func body(content: Content) -> some View {
        content.overlay(alignment: alignment) {
            SubmittedInkOverlay(
                snapshot: snapshot,
                font: font,
                duration: duration,
                lineLimit: lineLimit,
                alignment: alignment,
                onComplete: onComplete
            )
        }
    }
}

public extension View {
    /// Attaches a zero-hit-testing, 0-FPS-idle submitted-text ink-flow overlay driven by `snapshot`.
    func submittedInkOverlay(
        snapshot: SubmittedInkSnapshot?,
        font: Font = .system(size: 13.5, weight: .regular),
        duration: TimeInterval = SubmittedInkCurve.defaultDuration,
        lineLimit: Int = 4,
        alignment: Alignment = .leading,
        onComplete: ((UUID) -> Void)? = nil
    ) -> some View {
        modifier(
            SubmittedInkOverlayModifier(
                snapshot: snapshot,
                font: font,
                duration: duration,
                lineLimit: lineLimit,
                alignment: alignment,
                onComplete: onComplete
            )
        )
    }

    /// Binding-backed convenience overload that clears `snapshot` automatically once the dissolve finishes.
    func submittedInkOverlay(
        snapshot: Binding<SubmittedInkSnapshot?>,
        font: Font = .system(size: 13.5, weight: .regular),
        duration: TimeInterval = SubmittedInkCurve.defaultDuration,
        lineLimit: Int = 4,
        alignment: Alignment = .leading
    ) -> some View {
        modifier(
            SubmittedInkOverlayModifier(
                snapshot: snapshot.wrappedValue,
                font: font,
                duration: duration,
                lineLimit: lineLimit,
                alignment: alignment,
                onComplete: { completedID in
                    if snapshot.wrappedValue?.id == completedID {
                        snapshot.wrappedValue = nil
                    }
                }
            )
        )
    }
}
