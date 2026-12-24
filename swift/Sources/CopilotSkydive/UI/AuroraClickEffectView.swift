import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Target Window Frame Resolution

/// Pure window-hit resolver mapping a global CoreGraphics click point to the frontmost
/// normal external macOS application window bounds (`nil` on desktop/wallpaper/menu bar).
public enum ClickEffectWindowResolver {
    public static let minWindowSize = CGSize(width: 120.0, height: 80.0)
    public static let minWindowAlpha: Double = 0.01

    /// Iterates front-to-back over `CGWindowListCopyWindowInfo`-style dictionaries and returns
    /// the bounds of the first normal external window containing `cgPoint`, failing closed on
    /// missing/invalid bounds, non-zero layers, tiny helper windows, near-zero alpha, or own PID.
    public static func resolveWindowRect(
        at cgPoint: CGPoint,
        windowList: [[String: Any]],
        ownPID: pid_t
    ) -> CGRect? {
        guard cgPoint.x.isFinite, cgPoint.y.isFinite else { return nil }

        for entry in windowList {
            if let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
               ownerPID == ownPID {
                continue
            }
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == 0 else {
                continue
            }
            if let onscreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue,
               !onscreen {
                continue
            }
            if let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue {
                guard alpha.isFinite, alpha > minWindowAlpha else { continue }
            }
            guard let bounds = parseBounds(entry[kCGWindowBounds as String]),
                  bounds.size.width >= minWindowSize.width,
                  bounds.size.height >= minWindowSize.height else {
                continue
            }
            if bounds.contains(cgPoint) {
                return bounds
            }
        }
        return nil
    }

    private static func parseBounds(_ rawBounds: Any?) -> CGRect? {
        guard let dict = rawBounds as? [String: Any],
              let x = (dict["X"] as? NSNumber)?.doubleValue,
              let y = (dict["Y"] as? NSNumber)?.doubleValue,
              let width = (dict["Width"] as? NSNumber)?.doubleValue,
              let height = (dict["Height"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            return nil
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    public enum LiveLookupResult: Equatable, Sendable {
        /// WindowServer returned an authoritative on-screen window list (`nil` means empty desktop/wallpaper).
        case resolved(CGRect?)
        /// WindowServer window list was unavailable.
        case unavailable
    }

    /// Queries the live WindowServer for the normal external app window under `cgPoint`,
    /// distinguishing an authoritative empty-desktop miss from WindowServer unavailability.
    public static func resolveLiveTargetWindow(at cgPoint: CGPoint) -> LiveLookupResult {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return .unavailable
        }
        return .resolved(resolveWindowRect(at: cgPoint, windowList: windowList, ownPID: getpid()))
    }

    /// Queries the live WindowServer for the normal external app window under `cgPoint`.
    public static func resolveLiveTargetWindowRect(at cgPoint: CGPoint) -> CGRect? {
        switch resolveLiveTargetWindow(at: cgPoint) {
        case .resolved(let rect):
            return rect
        case .unavailable:
            return nil
        }
    }
}

// MARK: - Animation Curve Math

/// Pure deterministic animation evaluator driving the radial prism shockwave, pinpoint click flash,
/// and flowing Apple Intelligence window edge-glow rotation.
public enum AuroraClickEffectMath {
    public static let shockwaveEndProgress: Double = 0.78
    public static let impactFlashEndProgress: Double = 0.24
    public static let edgeGlowRiseStartProgress: Double = 0.08
    public static let edgeGlowPeakStartProgress: Double = 0.30
    public static let edgeGlowPeakEndProgress: Double = 0.58
    public static let edgeGlowTotalSweepDegrees: Double = 140.0
    public static let defaultFeatherMargin: CGFloat = 120.0
    public static let windowCornerRadius: CGFloat = 12.0

    public struct FrameState: Equatable, Sendable {
        public let progress: Double
        public let shockwaveRadius: CGFloat
        public let shockwaveThickness: CGFloat
        public let shockwaveOpacity: Double
        public let impactFlashOpacity: Double
        public let edgeGlowOpacity: Double
        public let edgeGlowAngleDegrees: Double
        public let isFinished: Bool

        public init(
            progress: Double,
            shockwaveRadius: CGFloat,
            shockwaveThickness: CGFloat,
            shockwaveOpacity: Double,
            impactFlashOpacity: Double,
            edgeGlowOpacity: Double,
            edgeGlowAngleDegrees: Double,
            isFinished: Bool
        ) {
            self.progress = progress
            self.shockwaveRadius = shockwaveRadius
            self.shockwaveThickness = shockwaveThickness
            self.shockwaveOpacity = shockwaveOpacity
            self.impactFlashOpacity = impactFlashOpacity
            self.edgeGlowOpacity = edgeGlowOpacity
            self.edgeGlowAngleDegrees = edgeGlowAngleDegrees
            self.isFinished = isFinished
        }
    }

    public struct ResolvedContainer: Equatable, Sendable {
        public let rect: CGRect
        public let cornerRadius: CGFloat
    }

    /// Returns `true` only when `localOrigin` lies within `canvasSize` (plus `margin` edge tolerance)
    /// so a ripple originating on another display never leaks onto this display as a full-screen edge glow.
    public static func isOriginWithinCanvas(
        _ localOrigin: CGPoint,
        canvasSize: CGSize,
        margin: CGFloat = 8.0
    ) -> Bool {
        guard localOrigin.x.isFinite,
              localOrigin.y.isFinite,
              canvasSize.width.isFinite,
              canvasSize.height.isFinite,
              canvasSize.width > 0.0,
              canvasSize.height > 0.0 else {
            return false
        }
        let canvasBounds = CGRect(origin: .zero, size: canvasSize)
        return canvasBounds.insetBy(dx: -margin, dy: -margin).contains(localOrigin)
    }

    /// Resolves the local clip container (`targetWindowLocalRect` clipped to the active canvas with
    /// `12pt` continuous corners, or full `canvasSize` with `0pt` corners when nil/outside display).
    public static func resolveContainer(
        targetWindowLocalRect: CGRect?,
        canvasSize: CGSize
    ) -> ResolvedContainer {
        let fullDisplay = CGRect(origin: .zero, size: canvasSize)
        guard let rawWindowRect = targetWindowLocalRect?.standardized,
              rawWindowRect.origin.x.isFinite,
              rawWindowRect.origin.y.isFinite,
              rawWindowRect.size.width.isFinite,
              rawWindowRect.size.height.isFinite else {
            return ResolvedContainer(rect: fullDisplay, cornerRadius: 0.0)
        }
        let clipped = rawWindowRect.intersection(fullDisplay)
        guard !clipped.isNull,
              clipped.width >= 40.0,
              clipped.height >= 40.0 else {
            return ResolvedContainer(rect: fullDisplay, cornerRadius: 0.0)
        }
        let isFullDisplayCoverage =
            abs(clipped.width - fullDisplay.width) <= 2.0 &&
            abs(clipped.height - fullDisplay.height) <= 2.0
        return ResolvedContainer(
            rect: clipped,
            cornerRadius: isFullDisplayCoverage ? 0.0 : windowCornerRadius
        )
    }

    /// Distance from `origin` to the farthest corner of `containerRect` plus feather margin so the
    /// radial wave cleanly washes past every edge for both corner clicks and center clicks.
    public static func maxSweepRadius(
        origin: CGPoint,
        containerRect: CGRect,
        featherMargin: CGFloat = defaultFeatherMargin
    ) -> CGFloat {
        let std = containerRect.standardized
        let dx = max(abs(origin.x - std.minX), abs(std.maxX - origin.x))
        let dy = max(abs(origin.y - std.minY), abs(std.maxY - origin.y))
        let cornerDistance = hypot(dx, dy)
        return max(1.0, cornerDistance + max(0.0, featherMargin))
    }

    public static func evaluate(
        elapsed: TimeInterval,
        duration: TimeInterval,
        origin: CGPoint,
        containerRect: CGRect
    ) -> FrameState {
        let maxR = maxSweepRadius(origin: origin, containerRect: containerRect)
        guard duration.isFinite, duration > 0.0, elapsed.isFinite else {
            return FrameState(
                progress: 1.0,
                shockwaveRadius: maxR,
                shockwaveThickness: 0.0,
                shockwaveOpacity: 0.0,
                impactFlashOpacity: 0.0,
                edgeGlowOpacity: 0.0,
                edgeGlowAngleDegrees: edgeGlowTotalSweepDegrees,
                isFinished: true
            )
        }

        let clampedElapsed = max(0.0, elapsed)
        let t = min(1.0, clampedElapsed / duration)
        if t >= 1.0 {
            return FrameState(
                progress: 1.0,
                shockwaveRadius: maxR,
                shockwaveThickness: 0.0,
                shockwaveOpacity: 0.0,
                impactFlashOpacity: 0.0,
                edgeGlowOpacity: 0.0,
                edgeGlowAngleDegrees: edgeGlowTotalSweepDegrees,
                isFinished: true
            )
        }

        // 1. Exponential ease-out radial wave sweep across `0.0 ... shockwaveEndProgress`
        let waveT = min(1.0, max(0.0, t / shockwaveEndProgress))
        let waveEaseOut = 1.0 - pow(1.0 - waveT, 3.0)
        let initialRadius: CGFloat = 10.0
        let shockwaveRadius = initialRadius + (maxR - initialRadius) * CGFloat(waveEaseOut)

        let minBand: CGFloat = 48.0
        let peakBand: CGFloat = min(260.0, max(120.0, maxR * 0.24))
        let shockwaveThickness = minBand + (peakBand - minBand) * CGFloat(sin(waveT * .pi * 0.65))

        let shockwaveOpacity: Double
        if t <= 0.0 || t >= shockwaveEndProgress {
            shockwaveOpacity = 0.0
        } else if t < 0.08 {
            shockwaveOpacity = smoothstep(edge0: 0.0, edge1: 0.08, x: t)
        } else if t <= 0.32 {
            shockwaveOpacity = 1.0
        } else {
            shockwaveOpacity = 1.0 - smoothstep(edge0: 0.32, edge1: shockwaveEndProgress, x: t)
        }

        // 2. Crisp pinpoint impact flash (`0.0 ... impactFlashEndProgress`)
        let impactFlashOpacity: Double
        if t >= impactFlashEndProgress {
            impactFlashOpacity = 0.0
        } else {
            let u = t / impactFlashEndProgress
            impactFlashOpacity = pow(1.0 - u, 1.8)
        }

        // 3. Flowing window edge-glow illumination (rises as wave washes over borders, peaks 0.30...0.58, fades to 0 by 1.0)
        let edgeGlowOpacity: Double
        if t <= edgeGlowRiseStartProgress {
            edgeGlowOpacity = 0.0
        } else if t < edgeGlowPeakStartProgress {
            edgeGlowOpacity = smoothstep(edge0: edgeGlowRiseStartProgress, edge1: edgeGlowPeakStartProgress, x: t)
        } else if t <= edgeGlowPeakEndProgress {
            edgeGlowOpacity = 1.0
        } else {
            edgeGlowOpacity = 1.0 - smoothstep(edge0: edgeGlowPeakEndProgress, edge1: 1.0, x: t)
        }

        // Smooth decelerating ~140° rotation that stays in motion all the way through fade-out.
        let rotationEase = 0.35 * t + 0.65 * (1.0 - pow(1.0 - t, 2.0))
        let edgeGlowAngleDegrees = rotationEase * edgeGlowTotalSweepDegrees

        return FrameState(
            progress: t,
            shockwaveRadius: shockwaveRadius,
            shockwaveThickness: shockwaveThickness,
            shockwaveOpacity: shockwaveOpacity,
            impactFlashOpacity: impactFlashOpacity,
            edgeGlowOpacity: edgeGlowOpacity,
            edgeGlowAngleDegrees: edgeGlowAngleDegrees,
            isFinished: false
        )
    }

    private static func smoothstep(edge0: Double, edge1: Double, x: Double) -> Double {
        guard edge1 > edge0 else { return x >= edge1 ? 1.0 : 0.0 }
        let u = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
        return u * u * (3.0 - 2.0 * u)
    }
}

// MARK: - Calibrated Light & Dark Palettes

internal struct AuroraClickPalette {
    let leadColor: Color
    let crestColor: Color
    let midColor: Color
    let tailColor: Color
    let specularColor: Color

    let waveAlpha: Double
    let waveChromaAlpha: Double
    let rimAlpha: Double
    let midGlowAlpha: Double
    let wideGlowAlpha: Double
    let impactCoreAlpha: Double

    static func resolve(style: ClickEffectStyle, isDarkBackdrop: Bool) -> AuroraClickPalette {
        switch (style, isDarkBackdrop) {
        case (.spark, true):
            // Spark Dark: golden amber -> coral rose -> violet -> ice cyan (high luminous pop)
            return AuroraClickPalette(
                leadColor: Color(red: 0.984, green: 0.749, blue: 0.141), // #FBBF24
                crestColor: Color(red: 0.984, green: 0.443, blue: 0.522), // #FB7185
                midColor: Color(red: 0.545, green: 0.361, blue: 0.965), // #8B5CF6
                tailColor: Color(red: 0.220, green: 0.741, blue: 0.973), // #38BDF8
                specularColor: Color.white,
                waveAlpha: 0.74,
                waveChromaAlpha: 0.42,
                rimAlpha: 0.94,
                midGlowAlpha: 0.62,
                wideGlowAlpha: 0.38,
                impactCoreAlpha: 0.96
            )

        case (.spark, false):
            // Spark Light: refined silk translucency keeping light-mode text legible
            return AuroraClickPalette(
                leadColor: Color(red: 0.984, green: 0.749, blue: 0.141), // #FBBF24
                crestColor: Color(red: 0.984, green: 0.443, blue: 0.522), // #FB7185
                midColor: Color(red: 0.545, green: 0.361, blue: 0.965), // #8B5CF6
                tailColor: Color(red: 0.220, green: 0.741, blue: 0.973), // #38BDF8
                specularColor: Color.white,
                waveAlpha: 0.50,
                waveChromaAlpha: 0.28,
                rimAlpha: 0.86,
                midGlowAlpha: 0.48,
                wideGlowAlpha: 0.28,
                impactCoreAlpha: 0.90
            )

        case (_, true):
            // Aurora Dark: vivid neon electric cyan -> royal indigo -> magenta -> sunset coral
            return AuroraClickPalette(
                leadColor: Color(red: 0.220, green: 0.741, blue: 0.973), // #38BDF8
                crestColor: Color(red: 0.388, green: 0.400, blue: 0.945), // #6366F1
                midColor: Color(red: 0.910, green: 0.475, blue: 0.976), // #E879F9
                tailColor: Color(red: 0.984, green: 0.573, blue: 0.235), // #FB923C
                specularColor: Color.white,
                waveAlpha: 0.76,
                waveChromaAlpha: 0.44,
                rimAlpha: 0.94,
                midGlowAlpha: 0.64,
                wideGlowAlpha: 0.40,
                impactCoreAlpha: 0.96
            )

        case (_, false):
            // Aurora Light: airy silk pastel cyan -> soft lavender -> rose pink -> warm champagne
            return AuroraClickPalette(
                leadColor: Color(red: 0.220, green: 0.741, blue: 0.973), // #38BDF8
                crestColor: Color(red: 0.655, green: 0.545, blue: 0.980), // #A78BFA
                midColor: Color(red: 0.957, green: 0.447, blue: 0.714), // #F472B6
                tailColor: Color(red: 0.984, green: 0.749, blue: 0.141), // #FBBF24
                specularColor: Color.white,
                waveAlpha: 0.48,
                waveChromaAlpha: 0.26,
                rimAlpha: 0.86,
                midGlowAlpha: 0.48,
                wideGlowAlpha: 0.26,
                impactCoreAlpha: 0.90
            )
        }
    }

    func cyclicBorderGradient(opacity: Double) -> Gradient {
        Gradient(stops: [
            .init(color: leadColor.opacity(opacity), location: 0.00),
            .init(color: crestColor.opacity(opacity), location: 0.25),
            .init(color: midColor.opacity(opacity), location: 0.50),
            .init(color: tailColor.opacity(opacity), location: 0.75),
            .init(color: leadColor.opacity(opacity), location: 1.00)
        ])
    }
}

// MARK: - GPU-Accelerated Aurora & Spark Overlay View (0% Idle CPU)

/// Renders active `.aurora` and `.spark` radial prism shockwaves and flowing inward window
/// edge-glows inside a single GPU-accelerated SwiftUI `Canvas`.
/// CRITICAL: Only mounts `TimelineView(.animation)` while `ripples` is non-empty so idle CPU is 0%.
internal struct AuroraClickEffectOverlayView: View {
    let ripples: [ClickRipple]
    @ObservedObject var geometry: CanvasGeometryModel
    let canvasSize: CGSize

    var body: some View {
        if ripples.isEmpty {
            EmptyView()
        } else {
            TimelineView(.animation) { timeline in
                Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                    let now = timeline.date
                    for ripple in ripples {
                        draw(ripple: ripple, at: now, in: &context, canvasSize: size)
                    }
                }
            }
            .frame(width: canvasSize.width, height: canvasSize.height)
            .allowsHitTesting(false)
        }
    }

    private func draw(
        ripple: ClickRipple,
        at now: Date,
        in context: inout GraphicsContext,
        canvasSize: CGSize
    ) {
        let localOrigin = geometry.localPoint(fromCG: ripple.screenPoint)
        guard AuroraClickEffectMath.isOriginWithinCanvas(localOrigin, canvasSize: canvasSize) else {
            return
        }
        let targetLocalRect = ripple.targetWindowRect.map { geometry.localRect(fromCG: $0) }
        let container = AuroraClickEffectMath.resolveContainer(
            targetWindowLocalRect: targetLocalRect,
            canvasSize: canvasSize
        )
        let containerRect = container.rect
        let cornerRadius = container.cornerRadius

        let elapsed = now.timeIntervalSince(ripple.createdAt)
        let frame = AuroraClickEffectMath.evaluate(
            elapsed: elapsed,
            duration: ripple.duration,
            origin: localOrigin,
            containerRect: containerRect
        )
        guard !frame.isFinished else { return }

        let palette = AuroraClickPalette.resolve(style: ripple.style, isDarkBackdrop: ripple.isDarkBackdrop)
        let clipPath = roundedPath(in: containerRect, cornerRadius: cornerRadius)

        var clipped = context
        clipped.clip(to: clipPath)

        // 1. Radial Prism Shockwave sweeping smoothly across the clicked window / display
        if frame.shockwaveOpacity > 0.001 {
            let rOuter = max(2.0, frame.shockwaveRadius)
            let rInner = max(0.0, rOuter - frame.shockwaveThickness)
            let waveAlpha = frame.shockwaveOpacity * palette.waveAlpha

            let prismGradient = Gradient(stops: [
                .init(color: Color.clear, location: 0.00),
                .init(color: palette.tailColor.opacity(waveAlpha * 0.42), location: 0.22),
                .init(color: palette.midColor.opacity(waveAlpha * 0.84), location: 0.48),
                .init(color: palette.crestColor.opacity(waveAlpha * 0.96), location: 0.72),
                .init(color: palette.leadColor.opacity(waveAlpha * 0.80), location: 0.88),
                .init(color: palette.specularColor.opacity(waveAlpha * 0.44), location: 0.95),
                .init(color: Color.clear, location: 1.00)
            ])

            clipped.fill(
                clipPath,
                with: .radialGradient(
                    prismGradient,
                    center: localOrigin,
                    startRadius: rInner,
                    endRadius: rOuter
                )
            )

            // Iridescent angular refraction shimmer riding along the wave crest
            let crestRadius = max(4.0, rOuter - frame.shockwaveThickness * 0.24)
            let crestStrokeWidth = max(10.0, frame.shockwaveThickness * 0.34)
            let chromaAlpha = frame.shockwaveOpacity * palette.waveChromaAlpha
            if chromaAlpha > 0.005 {
                let crestRect = CGRect(
                    x: localOrigin.x - crestRadius,
                    y: localOrigin.y - crestRadius,
                    width: crestRadius * 2.0,
                    height: crestRadius * 2.0
                )
                let crestPath = Path(ellipseIn: crestRect)
                clipped.drawLayer { waveLayer in
                    waveLayer.addFilter(.blur(radius: 14.0))
                    waveLayer.stroke(
                        crestPath,
                        with: .conicGradient(
                            palette.cyclicBorderGradient(opacity: chromaAlpha),
                            center: localOrigin,
                            angle: .degrees(frame.edgeGlowAngleDegrees * 0.85)
                        ),
                        lineWidth: crestStrokeWidth
                    )
                }
            }
        }

        // 2. Crisp Pinpoint Click Flash at `localOrigin` (0...240ms)
        if frame.impactFlashOpacity > 0.001 {
            let flash = frame.impactFlashOpacity
            let expand = 1.0 - flash

            let coreRadius = CGFloat(18.0 + 22.0 * expand)
            let coreRect = CGRect(
                x: localOrigin.x - coreRadius,
                y: localOrigin.y - coreRadius,
                width: coreRadius * 2.0,
                height: coreRadius * 2.0
            )
            let coreGradient = Gradient(stops: [
                .init(color: palette.specularColor.opacity(flash * palette.impactCoreAlpha), location: 0.0),
                .init(color: palette.leadColor.opacity(flash * 0.68), location: 0.38),
                .init(color: palette.crestColor.opacity(flash * 0.24), location: 0.72),
                .init(color: Color.clear, location: 1.0)
            ])
            clipped.fill(
                Path(ellipseIn: coreRect),
                with: .radialGradient(
                    coreGradient,
                    center: localOrigin,
                    startRadius: 0.0,
                    endRadius: coreRadius
                )
            )

            let ringRadius = CGFloat(8.0 + 38.0 * expand)
            let ringRect = CGRect(
                x: localOrigin.x - ringRadius,
                y: localOrigin.y - ringRadius,
                width: ringRadius * 2.0,
                height: ringRadius * 2.0
            )
            clipped.stroke(
                Path(ellipseIn: ringRect),
                with: .linearGradient(
                    Gradient(colors: [
                        palette.specularColor.opacity(flash * 0.92),
                        palette.leadColor.opacity(flash * 0.85)
                    ]),
                    startPoint: CGPoint(x: ringRect.minX, y: ringRect.minY),
                    endPoint: CGPoint(x: ringRect.maxX, y: ringRect.maxY)
                ),
                lineWidth: CGFloat(1.2 + 1.6 * flash)
            )
        }

        // 3. Apple Intelligence Flowing Inward Edge Glow (跑马灯内发光)
        if frame.edgeGlowOpacity > 0.001 {
            let glow = frame.edgeGlowOpacity
            let center = CGPoint(x: containerRect.midX, y: containerRect.midY)
            let angle = Angle.degrees(frame.edgeGlowAngleDegrees)

            // 3a. Soft 42pt feathered wide inward ambient halo
            let wideRect = containerRect.insetBy(dx: 2.0, dy: 2.0)
            if wideRect.width > 8.0, wideRect.height > 8.0 {
                let widePath = roundedPath(in: wideRect, cornerRadius: max(0.0, cornerRadius - 2.0))
                let wideShading = GraphicsContext.Shading.conicGradient(
                    palette.cyclicBorderGradient(opacity: glow * palette.wideGlowAlpha),
                    center: center,
                    angle: angle
                )
                clipped.drawLayer { halo in
                    halo.addFilter(.blur(radius: 20.0))
                    halo.stroke(widePath, with: wideShading, lineWidth: 24.0)
                }
            }

            // 3b. Luminous 18pt feathered mid inner bloom
            let midRect = containerRect.insetBy(dx: 1.5, dy: 1.5)
            if midRect.width > 6.0, midRect.height > 6.0 {
                let midPath = roundedPath(in: midRect, cornerRadius: max(0.0, cornerRadius - 1.5))
                let midShading = GraphicsContext.Shading.conicGradient(
                    palette.cyclicBorderGradient(opacity: glow * palette.midGlowAlpha),
                    center: center,
                    angle: angle
                )
                clipped.drawLayer { mid in
                    mid.addFilter(.blur(radius: 7.5))
                    mid.stroke(midPath, with: midShading, lineWidth: 10.5)
                }
            }

            // 3c. Crisp 2.5pt luminous inner rim + subtle specular highlight
            let rimRect = containerRect.insetBy(dx: 1.25, dy: 1.25)
            if rimRect.width > 4.0, rimRect.height > 4.0 {
                let rimPath = roundedPath(in: rimRect, cornerRadius: max(0.0, cornerRadius - 1.25))
                let rimShading = GraphicsContext.Shading.conicGradient(
                    palette.cyclicBorderGradient(opacity: glow * palette.rimAlpha),
                    center: center,
                    angle: angle
                )
                clipped.stroke(rimPath, with: rimShading, lineWidth: 2.5)

                let specularShading = GraphicsContext.Shading.conicGradient(
                    Gradient(stops: [
                        .init(color: palette.specularColor.opacity(glow * 0.34), location: 0.00),
                        .init(color: Color.clear, location: 0.16),
                        .init(color: Color.clear, location: 0.50),
                        .init(color: palette.specularColor.opacity(glow * 0.24), location: 0.66),
                        .init(color: Color.clear, location: 0.82),
                        .init(color: palette.specularColor.opacity(glow * 0.34), location: 1.00)
                    ]),
                    center: center,
                    angle: angle
                )
                clipped.stroke(rimPath, with: specularShading, lineWidth: 1.25)
            }
        }
    }

    private func roundedPath(in rect: CGRect, cornerRadius: CGFloat) -> Path {
        if cornerRadius > 0.0 {
            return Path(roundedRect: rect, cornerRadius: cornerRadius, style: .continuous)
        }
        return Path(rect)
    }
}
