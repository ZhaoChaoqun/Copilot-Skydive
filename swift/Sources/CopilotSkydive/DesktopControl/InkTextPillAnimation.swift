import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Explicit 6-stage lifecycle + settled state replicating original ChatGPT Skydive's `ink text1` pill choreography:
/// 1. `dotToRing`: Soft blurred dot fades/sharpens into a thick hollow black ring (`◯`, ~133ms)
/// 2. `ringHold`: Hollow black ring holds briefly (~65ms)
/// 3. `ringToMiniPill`: Ring stretches horizontally into a compact black capsule with right-aligned white dot (`[ ●]`, ~67ms)
/// 4. `streaming`: Characters stream rapidly left-to-right inside the expanding black pill with trailing white dot `●`
/// 5. `metaballDetach`: White dot glides right out of the pill pulling a concave liquid metaball neck while shrinking to solid black (`⚫`, ~150ms)
/// 6. `detachedDotHold`: Standalone solid black circle `⚫` hovers ~6–7pt to the right of the pill (~1.10s)
/// 7. `detachedDotFadeOut`: Solid black circle shrinks, blurs, and fades to alpha 0 (~150ms)
/// 8. `settled`: Final clean capsule (timeline paused, 0% idle GPU/CPU cost)
public enum InkTextPillPhase: String, Equatable, Sendable {
    case dotToRing
    case ringHold
    case ringToMiniPill
    case streaming
    case metaballDetach
    case detachedDotHold
    case detachedDotFadeOut
    case settled
}

/// Deterministic timing configuration for `ink text1` entrance, streaming, metaball detachment,
/// detached-dot dwell/fade, and fast left-to-right wipe dismissal.
public struct InkTextPillTiming: Equatable, Sendable {
    public var dotToRingDuration: Double
    public var ringHoldDuration: Double
    public var ringToMiniPillDuration: Double
    public var charactersPerSecond: Double
    public var minStreamDuration: Double
    public var maxStreamDuration: Double
    public var metaballDetachDuration: Double
    public var detachedDotHoldDuration: Double
    public var detachedDotFadeDuration: Double
    public var wipeExitDuration: Double

    public static let `default` = InkTextPillTiming()

    public init(
        dotToRingDuration: Double = 0.133,
        ringHoldDuration: Double = 0.065,
        ringToMiniPillDuration: Double = 0.067,
        charactersPerSecond: Double = 52.0,
        minStreamDuration: Double = 0.120,
        maxStreamDuration: Double = 1.150,
        metaballDetachDuration: Double = 0.150,
        detachedDotHoldDuration: Double = 1.100,
        detachedDotFadeDuration: Double = 0.150,
        wipeExitDuration: Double = 0.067
    ) {
        self.dotToRingDuration = max(0.01, dotToRingDuration)
        self.ringHoldDuration = max(0.0, ringHoldDuration)
        self.ringToMiniPillDuration = max(0.01, ringToMiniPillDuration)
        self.charactersPerSecond = max(1.0, charactersPerSecond)
        self.minStreamDuration = max(0.01, minStreamDuration)
        self.maxStreamDuration = max(self.minStreamDuration, maxStreamDuration)
        self.metaballDetachDuration = max(0.01, metaballDetachDuration)
        self.detachedDotHoldDuration = max(0.0, detachedDotHoldDuration)
        self.detachedDotFadeDuration = max(0.01, detachedDotFadeDuration)
        self.wipeExitDuration = max(0.01, wipeExitDuration)
    }

    public func streamDuration(characterCount: Int) -> Double {
        let count = max(1, characterCount)
        let raw = Double(count) / charactersPerSecond
        return min(maxStreamDuration, max(minStreamDuration, raw))
    }

    public var ringHoldEnd: Double { dotToRingDuration + ringHoldDuration }
    public var miniPillEnd: Double { ringHoldEnd + ringToMiniPillDuration }

    public func streamEnd(characterCount: Int) -> Double {
        miniPillEnd + streamDuration(characterCount: characterCount)
    }

    public func detachEnd(characterCount: Int) -> Double {
        streamEnd(characterCount: characterCount) + metaballDetachDuration
    }

    public func holdEnd(characterCount: Int) -> Double {
        detachEnd(characterCount: characterCount) + detachedDotHoldDuration
    }

    public func totalAnimationDuration(characterCount: Int) -> Double {
        holdEnd(characterCount: characterCount) + detachedDotFadeDuration
    }

    /// Evaluates the exact animation snapshot at `elapsed` seconds since pill appearance.
    /// When `isStreaming == true`, the pill overlaps the 265ms entrance choreography with incoming SSE
    /// generation and holds smoothly inside `.streaming` (with the trailing white dot alive) until
    /// finalized (`isStreaming == false`), never detaching the metaball prematurely mid-line.
    public func evaluate(
        elapsed rawElapsed: Double,
        characterCount rawCount: Int,
        isStreaming: Bool
    ) -> InkTextPillFrameState {
        let t = max(0.0, rawElapsed)
        if !isStreaming {
            return evaluate(elapsed: t, characterCount: rawCount)
        }
        if t < miniPillEnd {
            return evaluate(elapsed: t, characterCount: max(1, rawCount))
        }
        if rawCount <= 0 {
            return InkTextPillFrameState(
                phase: .streaming,
                isAnimating: true,
                revealedCharProgress: 0,
                revealedCharCount: 0,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: 0,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: 1,
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }
        let tStreamEnd = streamEnd(characterCount: rawCount)
        if t >= tStreamEnd {
            return InkTextPillFrameState(
                phase: .streaming,
                isAnimating: true,
                revealedCharProgress: Double(rawCount),
                revealedCharCount: rawCount,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: 1,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: 1,
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }
        return evaluate(elapsed: t, characterCount: rawCount)
    }

    /// Evaluates the exact animation snapshot at `elapsed` seconds since pill appearance.
    public func evaluate(elapsed rawElapsed: Double, characterCount rawCount: Int) -> InkTextPillFrameState {
        let count = max(1, rawCount)
        let t = max(0.0, rawElapsed)

        let tDotEnd = dotToRingDuration
        let tHoldEnd = ringHoldEnd
        let tMiniEnd = miniPillEnd
        let tStreamEnd = streamEnd(characterCount: count)
        let tDetachEnd = detachEnd(characterCount: count)
        let tHoldDotEnd = holdEnd(characterCount: count)
        let tTotalEnd = totalAnimationDuration(characterCount: count)

        if t < tDotEnd {
            let p = clamp01(t / tDotEnd)
            let scaleEase = easeOutCubic(p)
            // Soft blurred dark dot fades & sharpens during first ~45%, then white inner core blooms into hollow ring `◯`
            let appearP = clamp01(p / 0.45)
            let holeP = clamp01((p - 0.30) / 0.70)
            return InkTextPillFrameState(
                phase: .dotToRing,
                isAnimating: true,
                revealedCharProgress: 0,
                revealedCharCount: 0,
                ringAppearOpacity: easeOutQuad(appearP),
                ringAppearBlur: CGFloat(3.8 * (1.0 - easeOutQuad(appearP))),
                ringScale: CGFloat(0.38 + 0.62 * scaleEase),
                ringInnerWhiteRatio: CGFloat(0.50 * easeOutCubic(holeP)),
                pillMorphProgress: 0,
                textOpacity: 0,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: 0,
                detachedDotVisible: false,
                detachedDotOpacity: 0,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tHoldEnd {
            return InkTextPillFrameState(
                phase: .ringHold,
                isAnimating: true,
                revealedCharProgress: 0,
                revealedCharCount: 0,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0.50,
                pillMorphProgress: 0,
                textOpacity: 0,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: 0,
                detachedDotVisible: false,
                detachedDotOpacity: 0,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tMiniEnd {
            let p = clamp01((t - tHoldEnd) / ringToMiniPillDuration)
            let e = easeOutCubic(p)
            return InkTextPillFrameState(
                phase: .ringToMiniPill,
                isAnimating: true,
                revealedCharProgress: 0,
                revealedCharCount: 0,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: CGFloat(0.50 * (1.0 - e)),
                pillMorphProgress: CGFloat(e),
                textOpacity: 0,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: CGFloat(e),
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tStreamEnd {
            let streamDur = max(0.001, tStreamEnd - tMiniEnd)
            let p = clamp01((t - tMiniEnd) / streamDur)
            let charProg = p * Double(count)
            let revealed = min(count, max(1, Int(ceil(charProg))))
            let textFade = clamp01(p / 0.14)
            return InkTextPillFrameState(
                phase: .streaming,
                isAnimating: true,
                revealedCharProgress: charProg,
                revealedCharCount: revealed,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: textFade,
                metaballDetachProgress: 0,
                trailingWhiteDotRatio: 1,
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tDetachEnd {
            let p = clamp01((t - tStreamEnd) / metaballDetachDuration)
            // White center shrinks to 0 by p = 0.72 so the departing drop turns solid black `⚫` right as the metaball neck snaps
            let whiteShrink = clamp01(1.0 - easeInQuad(clamp01(p / 0.72)))
            return InkTextPillFrameState(
                phase: .metaballDetach,
                isAnimating: true,
                revealedCharProgress: Double(count),
                revealedCharCount: count,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: 1,
                metaballDetachProgress: CGFloat(p),
                trailingWhiteDotRatio: CGFloat(whiteShrink),
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tHoldDotEnd {
            return InkTextPillFrameState(
                phase: .detachedDotHold,
                isAnimating: true,
                revealedCharProgress: Double(count),
                revealedCharCount: count,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: 1,
                metaballDetachProgress: 1,
                trailingWhiteDotRatio: 0,
                detachedDotVisible: true,
                detachedDotOpacity: 1,
                detachedDotScale: 1,
                detachedDotBlur: 0
            )
        }

        if t < tTotalEnd {
            let p = clamp01((t - tHoldDotEnd) / detachedDotFadeDuration)
            let e = easeInCubic(p)
            return InkTextPillFrameState(
                phase: .detachedDotFadeOut,
                isAnimating: true,
                revealedCharProgress: Double(count),
                revealedCharCount: count,
                ringAppearOpacity: 1,
                ringAppearBlur: 0,
                ringScale: 1,
                ringInnerWhiteRatio: 0,
                pillMorphProgress: 1,
                textOpacity: 1,
                metaballDetachProgress: 1,
                trailingWhiteDotRatio: 0,
                detachedDotVisible: true,
                detachedDotOpacity: 1.0 - e,
                detachedDotScale: CGFloat(1.0 - 0.85 * e),
                detachedDotBlur: CGFloat(3.6 * e)
            )
        }

        return InkTextPillFrameState.settled(characterCount: count)
    }

    /// Evaluates the fast left-to-right clip wipe exit (`0 → 1` over `wipeExitDuration`, ~67ms).
    public func evaluateWipeExit(elapsed rawElapsed: Double) -> CGFloat {
        let p = clamp01(rawElapsed / wipeExitDuration)
        return CGFloat(easeInOutQuad(p))
    }

    /// Evaluates a clean fade-out snapshot when a streaming `ink text1` pill is cancelled/erased
    /// before finalization (especially while still inside its `<265ms` entrance choreography),
    /// preserving the frozen entrance/streaming frame without snapping to `.settled` or flashing full text.
    public func evaluateStreamingCancelExit(
        exitElapsed rawExitElapsed: Double,
        streamElapsedAtCancel: Double,
        characterCount rawCount: Int
    ) -> (frame: InkTextPillFrameState, opacity: Double, scale: CGFloat) {
        let p = clamp01(rawExitElapsed / wipeExitDuration)
        let eased = easeOutQuad(p)
        let opacity = max(0.0, 1.0 - eased)
        let scale = CGFloat(1.0 - 0.12 * eased)
        let frozenFrame = evaluate(
            elapsed: max(0.0, streamElapsedAtCancel),
            characterCount: rawCount,
            isStreaming: true
        )
        return (frame: frozenFrame, opacity: opacity, scale: scale)
    }

    private func clamp01(_ x: Double) -> Double {
        min(1.0, max(0.0, x))
    }

    private func easeOutQuad(_ x: Double) -> Double {
        1.0 - (1.0 - x) * (1.0 - x)
    }

    private func easeInQuad(_ x: Double) -> Double {
        x * x
    }

    private func easeInOutQuad(_ x: Double) -> Double {
        x < 0.5 ? (2.0 * x * x) : (1.0 - pow(-2.0 * x + 2.0, 2.0) / 2.0)
    }

    private func easeOutCubic(_ x: Double) -> Double {
        1.0 - pow(1.0 - x, 3.0)
    }

    private func easeInCubic(_ x: Double) -> Double {
        x * x * x
    }
}

/// Pure frame snapshot produced by `InkTextPillTiming.evaluate`.
public struct InkTextPillFrameState: Equatable, Sendable {
    public let phase: InkTextPillPhase
    public let isAnimating: Bool
    public let revealedCharProgress: Double
    public let revealedCharCount: Int
    public let ringAppearOpacity: Double
    public let ringAppearBlur: CGFloat
    public let ringScale: CGFloat
    public let ringInnerWhiteRatio: CGFloat
    public let pillMorphProgress: CGFloat
    public let textOpacity: Double
    public let metaballDetachProgress: CGFloat
    public let trailingWhiteDotRatio: CGFloat
    public let detachedDotVisible: Bool
    public let detachedDotOpacity: Double
    public let detachedDotScale: CGFloat
    public let detachedDotBlur: CGFloat

    public static func settled(characterCount: Int) -> InkTextPillFrameState {
        let count = max(1, characterCount)
        return InkTextPillFrameState(
            phase: .settled,
            isAnimating: false,
            revealedCharProgress: Double(count),
            revealedCharCount: count,
            ringAppearOpacity: 1,
            ringAppearBlur: 0,
            ringScale: 1,
            ringInnerWhiteRatio: 0,
            pillMorphProgress: 1,
            textOpacity: 1,
            metaballDetachProgress: 1,
            trailingWhiteDotRatio: 0,
            detachedDotVisible: false,
            detachedDotOpacity: 0,
            detachedDotScale: 0,
            detachedDotBlur: 0
        )
    }
}

/// Pure geometric layout & analytic G1-continuous liquid metaball bridge solver for `ink text1`.
public struct InkTextPillGeometry: Equatable, Sendable {
    public let pillRect: CGRect
    public let pillCornerRadius: CGFloat
    public let rightCapCenter: CGPoint
    public let rightCapRadius: CGFloat
    public let dotCenter: CGPoint
    public let dotOuterRadius: CGFloat
    public let dotInnerWhiteRadius: CGFloat
    public let dotGap: CGFloat
    public let metaballBridgeActive: Bool
    public let metaballBridgeProgress: CGFloat
    public let extraRightOverhang: CGFloat

    /// Computes exact pill + detached circle + metaball bridge geometry for any frame state.
    public static func compute(
        frame: InkTextPillFrameState,
        settledPillSize: CGSize,
        singleLinePillHeight: CGFloat,
        interpolatedTextSize: CGSize,
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        singleLineTextHeight: CGFloat? = nil
    ) -> InkTextPillGeometry {
        let finalW = max(32.0, settledPillSize.width)
        let finalH = max(28.0, settledPillSize.height)
        let baseH = min(finalH, max(28.0, singleLinePillHeight))
        let resolvedLineHeight = max(12.0, singleLineTextHeight ?? max(12.0, baseH - verticalPadding * 2.0))

        // Proportional scaling anchored to the standard 40pt pill reference:
        // dotRadius = 0.24 * baseH (9.6pt at 40pt), dotGap = 0.165 * baseH (6.6pt at 40pt) → +25.8pt ≈ +26pt overhang.
        let dotRadius = max(7.5, baseH * 0.24)
        let dotGap = max(5.0, baseH * 0.165)
        let overhangMargin = max(6.0, baseH * 0.15)
        let overhang = dotGap + dotRadius * 2.0 + overhangMargin

        // Hollow entrance ring diameter (~68% of single-line pill height, ~27.2pt at 40pt pill)
        let ringDiameter = max(22.0, baseH * 0.68)
        let ringRadius = ringDiameter * 0.5
        let ringCenterY = baseH * 0.5
        let ringCenterX = max(ringRadius, baseH * 0.5)

        // Internal white dot clearance inside the right end of the pill while streaming
        let streamingDotReserve = dotRadius * 1.9 + max(8.0, baseH * 0.20)
        // Multi-line corner radius cap aligned with original Skydive's 20pt rounded card at standard 40pt baseline,
        // scaling proportionally (0.50 * baseH) on large pills so 1-line capsule -> multi-line card morphs seamlessly.
        let multiLineMaxCornerRadius = max(20.0, baseH * 0.50)

        func resolvedCornerRadius(forHeight h: CGFloat) -> CGFloat {
            h <= baseH * 1.3
                ? min(multiLineMaxCornerRadius, h * 0.5)
                : min(multiLineMaxCornerRadius, h * 0.36)
        }

        func trailingDotY(for rect: CGRect, cornerRadius r: CGFloat) -> CGFloat {
            guard rect.height > baseH * 1.3 else {
                return rect.midY
            }
            let capR = min(r, min(rect.width, rect.height) * 0.5)
            let rawLastLineY = rect.maxY - verticalPadding - resolvedLineHeight * 0.5
            let minY = rect.minY + capR
            let maxY = max(minY, rect.maxY - capR)
            return min(max(rawLastLineY, minY), maxY)
        }

        let pillRect: CGRect
        let pillCornerRadius: CGFloat
        let dotCenter: CGPoint
        let dotOuterRadius: CGFloat
        let dotInnerWhiteRadius: CGFloat
        let bridgeActive: Bool
        let bridgeProgress: CGFloat

        switch frame.phase {
        case .dotToRing, .ringHold:
            let scaledR = ringRadius * frame.ringScale
            pillRect = CGRect(
                x: ringCenterX - scaledR,
                y: ringCenterY - scaledR,
                width: scaledR * 2.0,
                height: scaledR * 2.0
            )
            pillCornerRadius = scaledR
            dotCenter = CGPoint(x: ringCenterX, y: ringCenterY)
            dotOuterRadius = scaledR
            dotInnerWhiteRadius = scaledR * frame.ringInnerWhiteRatio
            bridgeActive = false
            bridgeProgress = 0

        case .ringToMiniPill:
            let e = frame.pillMorphProgress
            let miniW = min(finalW + streamingDotReserve, max(baseH * 1.18, horizontalPadding * 2.0 + streamingDotReserve))
            let curH = lerp(ringDiameter, baseH, e)
            let curW = lerp(ringDiameter, miniW, e)
            let curX = lerp(ringCenterX - ringRadius, 0.0, e)
            let curY = (baseH - curH) * 0.5
            pillRect = CGRect(x: curX, y: curY, width: curW, height: curH)
            pillCornerRadius = curH * 0.5
            let innerDotX = pillRect.maxX - curH * 0.42
            dotCenter = CGPoint(x: lerp(ringCenterX, innerDotX, e), y: pillRect.midY)
            dotOuterRadius = lerp(ringRadius, dotRadius, e)
            dotInnerWhiteRadius = lerp(ringRadius * 0.50, dotRadius * 0.62, e)
            bridgeActive = false
            bridgeProgress = 0

        case .streaming:
            let rawStreamW = interpolatedTextSize.width + horizontalPadding * 2.0 + streamingDotReserve
            let miniFloorW = max(baseH * 1.18, horizontalPadding * 2.0 + streamingDotReserve)
            let maxStreamW = finalW + streamingDotReserve
            let curW = min(maxStreamW, max(miniFloorW, rawStreamW))
            let rawStreamH = interpolatedTextSize.height + verticalPadding * 2.0
            let curH = min(finalH, max(baseH, rawStreamH))
            pillRect = CGRect(x: 0, y: 0, width: curW, height: curH)
            pillCornerRadius = resolvedCornerRadius(forHeight: curH)
            let streamingDotInset = min(curH * 0.42, dotRadius + max(9.0, baseH * 0.225))
            let dotY = trailingDotY(for: pillRect, cornerRadius: pillCornerRadius)
            dotCenter = CGPoint(x: pillRect.maxX - streamingDotInset, y: dotY)
            dotOuterRadius = dotRadius
            dotInnerWhiteRadius = dotRadius * 0.62
            bridgeActive = false
            bridgeProgress = 0

        case .metaballDetach:
            let p = frame.metaballDetachProgress
            let moveEase = easeInOutCubicCG(p)
            // Pill right edge smoothly relaxes from streaming width (with white-dot reserve) back to exact fit-content width
            let widthRelax = easeOutCubicCG(min(1.0, p / 0.55))
            let curW = lerp(finalW + streamingDotReserve * 0.55, finalW, widthRelax)
            pillRect = CGRect(x: 0, y: 0, width: curW, height: finalH)
            pillCornerRadius = resolvedCornerRadius(forHeight: finalH)

            let startDotInset = min(finalH * 0.40, dotRadius + max(8.0, baseH * 0.20))
            let startDotX = pillRect.maxX - startDotInset
            let endDotX = finalW + dotGap + dotRadius
            // Tiny elastic snap settle right after bridge breaks at p ≈ 0.80
            let snapAmplitude = max(1.1, baseH * 0.0275)
            let snapOvershoot: CGFloat = p > 0.78 ? sin(((p - 0.78) / 0.22) * .pi) * snapAmplitude : 0.0
            let curDotX = lerp(startDotX, endDotX, moveEase) + snapOvershoot
            let dotY = trailingDotY(for: pillRect, cornerRadius: pillCornerRadius)
            dotCenter = CGPoint(x: curDotX, y: dotY)
            dotOuterRadius = dotRadius
            dotInnerWhiteRadius = dotRadius * 0.62 * frame.trailingWhiteDotRatio
            // Active liquid metaball neck while pulling out of right cap until crisp snap at p = 0.80
            let snapThreshold: CGFloat = 0.80
            bridgeActive = (p > 0.04 && p < snapThreshold)
            bridgeProgress = bridgeActive ? min(1.0, max(0.0, (p - 0.04) / (snapThreshold - 0.04))) : 0.0

        case .detachedDotHold, .detachedDotFadeOut, .settled:
            pillRect = CGRect(x: 0, y: 0, width: finalW, height: finalH)
            pillCornerRadius = resolvedCornerRadius(forHeight: finalH)
            let dotY = trailingDotY(for: pillRect, cornerRadius: pillCornerRadius)
            dotCenter = CGPoint(x: finalW + dotGap + dotRadius, y: dotY)
            dotOuterRadius = dotRadius * max(0.0, frame.detachedDotScale)
            dotInnerWhiteRadius = 0
            bridgeActive = false
            bridgeProgress = 0
        }

        let rightCapRadius = min(pillCornerRadius, min(pillRect.width, pillRect.height) * 0.5)
        let rightCapCenterY: CGFloat = {
            switch frame.phase {
            case .dotToRing, .ringHold, .ringToMiniPill:
                return pillRect.midY
            case .streaming, .metaballDetach, .detachedDotHold, .detachedDotFadeOut, .settled:
                return dotCenter.y
            }
        }()
        let rightCapCenter = CGPoint(x: pillRect.maxX - rightCapRadius, y: rightCapCenterY)

        return InkTextPillGeometry(
            pillRect: pillRect,
            pillCornerRadius: pillCornerRadius,
            rightCapCenter: rightCapCenter,
            rightCapRadius: rightCapRadius,
            dotCenter: dotCenter,
            dotOuterRadius: dotOuterRadius,
            dotInnerWhiteRadius: dotInnerWhiteRadius,
            dotGap: dotGap,
            metaballBridgeActive: bridgeActive,
            metaballBridgeProgress: bridgeProgress,
            extraRightOverhang: overhang
        )
    }

    /// Constructs a razor-sharp, G1-tangent-continuous concave liquid metaball bridge connecting
    /// `leftCircle` (pill right cap) and `rightCircle` (departing black dot) using the exact
    /// two-circle Law-of-Cosines + external-tangent metaball construction.
    /// Works seamlessly across overlapping, kissing, and separated circles of any radius ratio;
    /// returns `nil` only when circles are nested (`d <= |r1 - r2|`) or past the snap threshold.
    public static func metaballBridgePath(
        leftCenter c1: CGPoint,
        leftRadius r1: CGFloat,
        rightCenter c2: CGPoint,
        rightRadius r2: CGFloat,
        progress tRaw: CGFloat
    ) -> CGPath? {
        let t = min(1.0, max(0.0, tRaw))
        let d = c2.x - c1.x
        guard r1 > 1.0, r2 > 1.0, d > abs(r1 - r2) + 0.5, t < 0.999 else {
            return nil
        }

        let midY = c1.y
        let ease = easeInOutCubicCG(t)

        // Exact intersection half-angles when circles overlap (`d < r1 + r2`), smoothly 0 once separated
        let u1: CGFloat
        let u2: CGFloat
        if d < r1 + r2 {
            let cosU1 = min(1.0, max(-1.0, (r1 * r1 + d * d - r2 * r2) / (2.0 * r1 * d)))
            let cosU2 = min(1.0, max(-1.0, (r2 * r2 + d * d - r1 * r1) / (2.0 * r2 * d)))
            u1 = acos(cosU1)
            u2 = acos(cosU2)
        } else {
            u1 = 0
            u2 = 0
        }

        // External common tangent spread angle
        let cosMaxSpread = min(1.0, max(-1.0, (r1 - r2) / d))
        let maxSpread = acos(cosMaxSpread)

        // Spread factor starts generous (~0.56) for juicy meniscus and narrows smoothly (~0.26) right before snap
        let v = lerp(0.56, 0.26, ease)
        let theta1 = u1 + (maxSpread - u1) * v
        let theta2 = u2 + ((.pi - maxSpread) - u2) * v

        let p1Top = CGPoint(x: c1.x + r1 * cos(theta1), y: midY - r1 * sin(theta1))
        let p1Bot = CGPoint(x: c1.x + r1 * cos(theta1), y: midY + r1 * sin(theta1))
        let p2Top = CGPoint(x: c2.x - r2 * cos(theta2), y: midY - r2 * sin(theta2))
        let p2Bot = CGPoint(x: c2.x - r2 * cos(theta2), y: midY + r2 * sin(theta2))

        // Outward-facing circle unit tangents pointing across the bridge for exact G1 smoothness
        let t1Dir = CGPoint(x: sin(theta1), y: cos(theta1))
        let t2Dir = CGPoint(x: -sin(theta2), y: cos(theta2))

        let chordDist = hypot(p2Top.x - p1Top.x, p2Top.y - p1Top.y)
        guard chordDist > 0.25 else { return nil }

        // Handle length scales with chord and pinches the hourglass waist smoothly toward midline as t -> 1
        let handleRate = lerp(1.35, 1.95, ease)
        let baseHandle = min(v * handleRate, chordDist / max(1.0, r1 + r2))
        let d2 = baseHandle * min(1.0, (d * 2.0) / max(1.0, r1 + r2))

        var h1 = r1 * d2
        var h2 = r2 * d2

        // Clamp vertical dip of cubic control points so top & bottom concave curves never cross midY
        let maxAnchorHeight = min(midY - p1Top.y, midY - p2Top.y)
        let waistFloor = max(0.45, maxAnchorHeight * pow(1.0 - t, 1.35) * 0.65)
        if t1Dir.y > 0.05 {
            let maxH1 = max(0.0, (midY - waistFloor - p1Top.y) / t1Dir.y)
            h1 = min(h1, maxH1)
        }
        if t2Dir.y > 0.05 {
            let maxH2 = max(0.0, (midY - waistFloor - p2Top.y) / t2Dir.y)
            h2 = min(h2, maxH2)
        }

        let ctrl1Top = CGPoint(x: p1Top.x + t1Dir.x * h1, y: p1Top.y + t1Dir.y * h1)
        let ctrl2Top = CGPoint(x: p2Top.x + t2Dir.x * h2, y: p2Top.y + t2Dir.y * h2)
        let ctrl1Bot = CGPoint(x: ctrl1Top.x, y: 2.0 * midY - ctrl1Top.y)
        let ctrl2Bot = CGPoint(x: ctrl2Top.x, y: 2.0 * midY - ctrl2Top.y)

        let path = CGMutablePath()
        path.move(to: p1Top)
        path.addCurve(to: p2Top, control1: ctrl1Top, control2: ctrl2Top)
        path.addLine(to: p2Bot)
        path.addCurve(to: p1Bot, control1: ctrl2Bot, control2: ctrl1Bot)
        path.closeSubpath()
        return path
    }

    private static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private static func easeOutCubicCG(_ x: CGFloat) -> CGFloat {
        let inv = 1.0 - min(1.0, max(0.0, x))
        return 1.0 - inv * inv * inv
    }

    private static func easeInOutCubicCG(_ x: CGFloat) -> CGFloat {
        let clamped = min(1.0, max(0.0, x))
        return clamped < 0.5
            ? (4.0 * clamped * clamped * clamped)
            : (1.0 - pow(-2.0 * clamped + 2.0, 3.0) / 2.0)
    }
}

/// Precomputed per-grapheme-cluster layout metrics for smooth subpixel streaming expansion.
internal struct InkTextPrefixMetrics: Equatable {
    let characters: [Character]
    /// Prefix bounding sizes for `count = 1 ... characters.count`
    let prefixSizes: [CGSize]
    let singleLineHeight: CGFloat
    let fullTextSize: CGSize

    static func measure(
        text: String,
        fontSize: CGFloat,
        fontName: String?,
        weight: NSFont.Weight,
        maxTextWidth: CGFloat
    ) -> InkTextPrefixMetrics {
        let chars = Array(text)
        let nsFont: NSFont = {
            if let fontName, !fontName.isEmpty, let custom = NSFont(name: fontName, size: fontSize) {
                return custom
            }
            return NSFont.systemFont(ofSize: fontSize, weight: weight)
        }()

        let attrs: [NSAttributedString.Key: Any] = [.font: nsFont]
        let singleLineH = ceil(("Ag汉" as NSString).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        ).height)

        guard !chars.isEmpty else {
            let emptySize = CGSize(width: 12, height: max(16, singleLineH))
            return InkTextPrefixMetrics(
                characters: [],
                prefixSizes: [emptySize],
                singleLineHeight: max(16, singleLineH),
                fullTextSize: emptySize
            )
        }

        let constraint = CGSize(width: max(24, maxTextWidth), height: CGFloat.greatestFiniteMagnitude)
        var sizes: [CGSize] = []
        sizes.reserveCapacity(chars.count)

        var running = ""
        running.reserveCapacity(text.utf8.count)
        for ch in chars {
            running.append(ch)
            let rect = (running as NSString).boundingRect(
                with: constraint,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            sizes.append(CGSize(
                width: min(maxTextWidth, ceil(rect.width)),
                height: max(singleLineH, ceil(rect.height))
            ))
        }

        let full = sizes.last ?? CGSize(width: 24, height: singleLineH)
        return InkTextPrefixMetrics(
            characters: chars,
            prefixSizes: sizes,
            singleLineHeight: max(16, singleLineH),
            fullTextSize: full
        )
    }

    func interpolatedSize(at charProgress: Double, calibratedFullSize: CGSize? = nil) -> CGSize {
        guard !prefixSizes.isEmpty else { return calibratedFullSize ?? fullTextSize }
        if charProgress <= 0 {
            return CGSize(width: 0, height: singleLineHeight)
        }
        let maxIdx = prefixSizes.count - 1
        let scaled = min(Double(prefixSizes.count), max(0.0, charProgress))
        let upper = min(maxIdx, max(0, Int(ceil(scaled)) - 1))
        let lower = max(0, upper - 1)
        let frac = CGFloat(scaled - floor(scaled))

        let raw: CGSize
        if upper == 0 {
            let first = prefixSizes[0]
            raw = CGSize(width: first.width * (frac == 0 ? 1.0 : frac), height: first.height)
        } else if frac == 0 {
            raw = prefixSizes[upper]
        } else {
            let a = prefixSizes[lower]
            let b = prefixSizes[upper]
            raw = CGSize(
                width: a.width + (b.width - a.width) * frac,
                height: a.height + (b.height - a.height) * frac
            )
        }

        // Calibrate linearly against SwiftUI's actual measured text box so streaming converges with 0.0pt jump
        if let target = calibratedFullSize, fullTextSize.width > 1, fullTextSize.height > 1 {
            let scaleX = target.width / fullTextSize.width
            let scaleY = target.height / fullTextSize.height
            return CGSize(
                width: min(target.width, raw.width * scaleX),
                height: min(target.height, max(singleLineHeight, raw.height * scaleY))
            )
        }
        return raw
    }

    func prefixString(count: Int) -> String {
        guard count > 0 else { return "" }
        if count >= characters.count {
            return String(characters)
        }
        return String(characters.prefix(count))
    }
}

/// Snapshot of a recently removed floating label so `InkOverlayCanvasView` can play
/// the exact 67ms left-to-right clip-mask wipe exit (or clean fade-out for early-cancelled streaming pills)
/// while `AppState.floatingLabels` updates synchronously.
internal struct ExitingFloatingLabel: Identifiable, Equatable {
    let id: String
    let label: FloatingLabel
    let exitStartTime: TimeInterval
    let wipeDuration: Double
    let streamElapsedAtCancel: Double?

    init(
        id: String,
        label: FloatingLabel,
        exitStartTime: TimeInterval,
        wipeDuration: Double,
        streamElapsedAtCancel: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.exitStartTime = exitStartTime
        self.wipeDuration = wipeDuration
        self.streamElapsedAtCancel = streamElapsedAtCancel
    }
}

/// Left-to-right clip-mask wipe modifier matching original ChatGPT Skydive's crisp ~67ms clear sweep.
public struct LeftToRightWipeMask: Shape {
    /// `0.0` = fully visible, `1.0` = fully wiped away from left to right.
    public var progress: CGFloat

    public init(progress: CGFloat) {
        self.progress = progress
    }

    public var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    public func path(in rect: CGRect) -> Path {
        let clamped = min(1.0, max(0.0, progress))
        let padY: CGFloat = 24
        let wipeOriginX = rect.minX + rect.width * clamped
        let remainingW = max(0, rect.maxX - wipeOriginX)
        return Path(CGRect(
            x: wipeOriginX,
            y: rect.minY - padY,
            width: remainingW,
            height: rect.height + padY * 2
        ))
    }
}

/// Applies the 67ms left-to-right wipe mask to any arbitrary exiting label (e.g. borderless `ink bg off` text1).
internal struct TimedWipeExitWrapper<Content: View>: View {
    let startTime: TimeInterval
    let timing: InkTextPillTiming
    private let content: () -> Content

    init(
        startTime: TimeInterval,
        timing: InkTextPillTiming = .default,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.startTime = startTime
        self.timing = timing
        self.content = content
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = max(0.0, timeline.date.timeIntervalSinceReferenceDate - startTime)
            let progress = timing.evaluateWipeExit(elapsed: elapsed)
            content()
                .mask(LeftToRightWipeMask(progress: progress))
        }
    }
}

/// 1:1 clean-room SwiftUI renderer for original ChatGPT Skydive's `ink text1` pill choreography:
/// blurred dot → hollow black ring `◯` → mini pill `[ ●]` → high-speed character streaming with trailing white dot →
/// G1-continuous liquid metaball detachment into standalone solid black circle `⚫` → ~1.1s dwell →
/// blur-shrink fade-out, plus ~67ms left-to-right wipe sweep on clear/dismissal.
internal struct InkTextPillAnimatedView: View {
    let text: String
    let font: Font
    let nsFontWeight: NSFont.Weight
    let fontSize: CGFloat
    let fontName: String?
    let textColor: Color
    let pillFillColor: Color
    let dotHoleColor: Color
    let isTransparentBG: Bool
    let maxTextWidth: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let singleLineVerticalPadding: CGFloat?
    let multilineAlignment: TextAlignment
    let isStreaming: Bool
    let wipeExitStartTime: TimeInterval?
    let streamElapsedAtCancel: Double?
    let timing: InkTextPillTiming

    @State private var animationStartTime: TimeInterval?
    @State private var hasSettled: Bool = false
    @State private var metrics: InkTextPrefixMetrics

    init(
        text: String,
        font: Font,
        nsFontWeight: NSFont.Weight,
        fontSize: CGFloat,
        fontName: String?,
        textColor: Color,
        pillFillColor: Color,
        dotHoleColor: Color,
        isTransparentBG: Bool,
        maxTextWidth: CGFloat,
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        singleLineVerticalPadding: CGFloat? = nil,
        multilineAlignment: TextAlignment,
        isStreaming: Bool = false,
        wipeExitStartTime: TimeInterval? = nil,
        streamElapsedAtCancel: Double? = nil,
        timing: InkTextPillTiming = .default
    ) {
        self.text = text
        self.font = font
        self.nsFontWeight = nsFontWeight
        self.fontSize = fontSize
        self.fontName = fontName
        self.textColor = textColor
        self.pillFillColor = pillFillColor
        self.dotHoleColor = dotHoleColor
        self.isTransparentBG = isTransparentBG
        self.maxTextWidth = maxTextWidth
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.singleLineVerticalPadding = singleLineVerticalPadding
        self.multilineAlignment = multilineAlignment
        self.isStreaming = isStreaming
        self.wipeExitStartTime = wipeExitStartTime
        self.streamElapsedAtCancel = streamElapsedAtCancel
        self.timing = timing
        _metrics = State(initialValue: InkTextPrefixMetrics.measure(
            text: text,
            fontSize: fontSize,
            fontName: fontName,
            weight: nsFontWeight,
            maxTextWidth: maxTextWidth
        ))
    }

    private var shouldRunTimeline: Bool {
        if wipeExitStartTime != nil {
            return true
        }
        return animationStartTime != nil && (!hasSettled || isStreaming)
    }

    var body: some View {
        // Settled layout blueprint: keeps NSHostingView.fittingSize & hit-testing bounds 100% stable at fit-content width.
        // Uses a single-space placeholder while empty during colon-triggered streaming entrance so single-line height stays valid.
        let blueprintText = text.isEmpty ? " " : text
        let settledContent = FitContentMaxWidthLayout(maxWidth: maxTextWidth) {
            SFSymbolRichText.renderText(blueprintText)
                .font(font)
                .foregroundStyle(textColor)
                .lineLimit(nil)
                .multilineTextAlignment(multilineAlignment)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)

        TimelineView(.animation(paused: !shouldRunTimeline)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            let actualCharCount = metrics.characters.count
            let charCount = max(1, actualCharCount)
            let streamingCancelExit: (frame: InkTextPillFrameState, opacity: Double, scale: CGFloat)? = {
                guard let exitStart = wipeExitStartTime else { return nil }
                let mountedElapsed = animationStartTime.map { max(0.0, exitStart - $0) }
                let cancelElapsed: Double?
                if let explicit = streamElapsedAtCancel {
                    cancelElapsed = explicit
                } else if isStreaming {
                    cancelElapsed = mountedElapsed ?? 0.0
                } else if let mountedElapsed, mountedElapsed < timing.miniPillEnd {
                    cancelElapsed = mountedElapsed
                } else {
                    cancelElapsed = nil
                }
                guard let cancelElapsed else { return nil }
                return timing.evaluateStreamingCancelExit(
                    exitElapsed: max(0.0, now - exitStart),
                    streamElapsedAtCancel: cancelElapsed,
                    characterCount: actualCharCount
                )
            }()

            let frameState: InkTextPillFrameState = {
                if let cancelExit = streamingCancelExit {
                    return cancelExit.frame
                }
                if wipeExitStartTime != nil {
                    return .settled(characterCount: charCount)
                }
                guard let start = animationStartTime, (!hasSettled || isStreaming) else {
                    return .settled(characterCount: charCount)
                }
                let elapsed = max(0.0, now - start)
                return timing.evaluate(
                    elapsed: elapsed,
                    characterCount: actualCharCount,
                    isStreaming: isStreaming
                )
            }()

            let wipeProgress: CGFloat = {
                guard streamingCancelExit == nil, let exitStart = wipeExitStartTime else { return 0.0 }
                return timing.evaluateWipeExit(elapsed: max(0.0, now - exitStart))
            }()

            settledContent
                .opacity(0.0)
                .overlay(alignment: .topLeading) {
                    GeometryReader { proxy in
                        let settledSize = proxy.size
                        let singleLinePadV = singleLineVerticalPadding ?? verticalPadding
                        let singleLinePillH = metrics.singleLineHeight + singleLinePadV * 2.0
                        let calibratedTextBox = CGSize(
                            width: max(1, settledSize.width - horizontalPadding * 2.0),
                            height: max(1, settledSize.height - verticalPadding * 2.0)
                        )
                        let interpTextSize = metrics.interpolatedSize(
                            at: frameState.revealedCharProgress,
                            calibratedFullSize: calibratedTextBox
                        )
                        let geom = InkTextPillGeometry.compute(
                            frame: frameState,
                            settledPillSize: settledSize,
                            singleLinePillHeight: singleLinePillH,
                            interpolatedTextSize: interpTextSize,
                            horizontalPadding: horizontalPadding,
                            verticalPadding: verticalPadding,
                            singleLineTextHeight: metrics.singleLineHeight
                        )

                        let totalCanvasW = max(settledSize.width, geom.pillRect.maxX) + geom.extraRightOverhang + 16.0
                        let totalCanvasH = max(settledSize.height, geom.pillRect.maxY) + 16.0

                        let animatedVisual = ZStack(alignment: .topLeading) {
                            // Layer 1: Unified Retina vector Canvas (ring / expanding capsule / G1 liquid metaball bridge / detached black dot)
                            Canvas { ctx, _ in
                                drawPillAndMetaball(
                                    in: &ctx,
                                    frame: frameState,
                                    geom: geom
                                )
                            }
                            .frame(width: totalCanvasW, height: totalCanvasH)
                            .shadow(
                                color: isTransparentBG ? Color.clear : Color.black.opacity(0.22),
                                radius: 7,
                                x: 0,
                                y: 2.5
                            )

                            // Layer 2: Crisp streaming / settled white text clipped cleanly inside the live pill capsule
                            if frameState.textOpacity > 0.001 {
                                let visibleText = (frameState.phase == .streaming)
                                    ? metrics.prefixString(count: frameState.revealedCharCount)
                                    : text
                                FitContentMaxWidthLayout(maxWidth: maxTextWidth) {
                                    SFSymbolRichText.renderText(visibleText)
                                        .font(font)
                                        .foregroundStyle(textColor)
                                        .lineLimit(nil)
                                        .multilineTextAlignment(multilineAlignment)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, horizontalPadding)
                                .padding(.vertical, verticalPadding)
                                .opacity(frameState.textOpacity)
                                .mask(alignment: .topLeading) {
                                    RoundedRectangle(cornerRadius: geom.pillCornerRadius, style: .continuous)
                                        .frame(width: max(1, geom.pillRect.width), height: max(1, geom.pillRect.height))
                                        .offset(x: geom.pillRect.minX, y: geom.pillRect.minY)
                                }
                            }
                        }
                        .frame(width: totalCanvasW, height: totalCanvasH, alignment: .topLeading)

                        if let cancelExit = streamingCancelExit {
                            animatedVisual
                                .scaleEffect(cancelExit.scale, anchor: .leading)
                                .opacity(cancelExit.opacity)
                        } else if wipeExitStartTime != nil {
                            animatedVisual
                                .mask(LeftToRightWipeMask(progress: wipeProgress))
                        } else {
                            animatedVisual
                        }
                    }
                }
                .onChange(of: frameState.phase) { _, newPhase in
                    if newPhase == .settled && wipeExitStartTime == nil && !isStreaming {
                        hasSettled = true
                    }
                }
        }
        .onAppear {
            if wipeExitStartTime == nil && animationStartTime == nil {
                hasSettled = false
                animationStartTime = Date().timeIntervalSinceReferenceDate
            }
        }
        .onChange(of: text) { oldText, newText in
            let updatedMetrics = InkTextPrefixMetrics.measure(
                text: newText,
                fontSize: fontSize,
                fontName: fontName,
                weight: nsFontWeight,
                maxTextWidth: maxTextWidth
            )
            metrics = updatedMetrics
            guard wipeExitStartTime == nil else { return }
            let now = Date().timeIntervalSinceReferenceDate
            hasSettled = false
            if let start = animationStartTime {
                let elapsed = max(0.0, now - start)
                if elapsed < timing.miniPillEnd {
                    // Overlap incoming SSE deltas seamlessly with the in-flight 265ms entrance animation
                    // without restarting or snapping the ring-to-pill morph.
                    return
                }
                if newText.hasPrefix(oldText) && newText.count > oldText.count {
                    // C0-continuous incremental append: resume directly from the currently revealed glyph count.
                    let oldCount = oldText.count
                    let prevRevealed: Double
                    if oldCount == 0 {
                        prevRevealed = 0.0
                    } else {
                        let prevFrame = timing.evaluate(
                            elapsed: elapsed,
                            characterCount: oldCount,
                            isStreaming: isStreaming
                        )
                        prevRevealed = min(Double(oldCount), prevFrame.revealedCharProgress)
                    }
                    let newCount = max(1, updatedMetrics.characters.count)
                    let newStreamDur = timing.streamDuration(characterCount: newCount)
                    let prevRatio = prevRevealed / Double(newCount)
                    let resumeOffset = timing.miniPillEnd + prevRatio * newStreamDur
                    animationStartTime = now - resumeOffset
                    return
                }
            }
            // Fresh text replacement on an already-mounted pill: skip entrance ring and stream smoothly
            animationStartTime = now - timing.miniPillEnd
        }
        .onChange(of: isStreaming) { wasStreaming, nowStreaming in
            guard wasStreaming && !nowStreaming, wipeExitStartTime == nil, let start = animationStartTime else {
                return
            }
            let now = Date().timeIntervalSinceReferenceDate
            let elapsed = max(0.0, now - start)
            let charCount = max(1, metrics.characters.count)
            let streamEnd = timing.streamEnd(characterCount: charCount)
            // If we held at the end of `.streaming` waiting for `\n`, begin metaball detachment cleanly now.
            if elapsed > streamEnd {
                animationStartTime = now - streamEnd
            }
            hasSettled = false
        }
    }

    private func drawPillAndMetaball(
        in ctx: inout GraphicsContext,
        frame: InkTextPillFrameState,
        geom: InkTextPillGeometry
    ) {
        switch frame.phase {
        case .dotToRing, .ringHold:
            ctx.drawLayer { layer in
                layer.opacity = frame.ringAppearOpacity
                if frame.ringAppearBlur > 0.05 {
                    layer.addFilter(.blur(radius: frame.ringAppearBlur))
                }
                let outerRect = CGRect(
                    x: geom.dotCenter.x - geom.dotOuterRadius,
                    y: geom.dotCenter.y - geom.dotOuterRadius,
                    width: geom.dotOuterRadius * 2.0,
                    height: geom.dotOuterRadius * 2.0
                )
                layer.fill(Path(ellipseIn: outerRect), with: .color(pillFillColor))

                if geom.dotInnerWhiteRadius > 0.3 {
                    let innerRect = CGRect(
                        x: geom.dotCenter.x - geom.dotInnerWhiteRadius,
                        y: geom.dotCenter.y - geom.dotInnerWhiteRadius,
                        width: geom.dotInnerWhiteRadius * 2.0,
                        height: geom.dotInnerWhiteRadius * 2.0
                    )
                    layer.fill(Path(ellipseIn: innerRect), with: .color(dotHoleColor))
                }
            }

        case .ringToMiniPill, .streaming:
            let pillPath = Path(
                roundedRect: geom.pillRect,
                cornerRadius: geom.pillCornerRadius,
                style: .continuous
            )
            ctx.fill(pillPath, with: .color(pillFillColor))

            if geom.dotInnerWhiteRadius > 0.3 {
                let whiteDotRect = CGRect(
                    x: geom.dotCenter.x - geom.dotInnerWhiteRadius,
                    y: geom.dotCenter.y - geom.dotInnerWhiteRadius,
                    width: geom.dotInnerWhiteRadius * 2.0,
                    height: geom.dotInnerWhiteRadius * 2.0
                )
                ctx.fill(Path(ellipseIn: whiteDotRect), with: .color(dotHoleColor))
            }

        case .metaballDetach:
            // Draw pill + concave liquid metaball bridge + departing black circle in one unified layer (zero alpha-seam overlap)
            ctx.drawLayer { layer in
                let pillPath = Path(
                    roundedRect: geom.pillRect,
                    cornerRadius: geom.pillCornerRadius,
                    style: .continuous
                )
                layer.fill(pillPath, with: .color(pillFillColor))

                if geom.metaballBridgeActive,
                   let bridgeCG = InkTextPillGeometry.metaballBridgePath(
                       leftCenter: geom.rightCapCenter,
                       leftRadius: geom.rightCapRadius,
                       rightCenter: geom.dotCenter,
                       rightRadius: geom.dotOuterRadius,
                       progress: geom.metaballBridgeProgress
                   ) {
                    layer.fill(Path(bridgeCG), with: .color(pillFillColor))
                }

                let dotRect = CGRect(
                    x: geom.dotCenter.x - geom.dotOuterRadius,
                    y: geom.dotCenter.y - geom.dotOuterRadius,
                    width: geom.dotOuterRadius * 2.0,
                    height: geom.dotOuterRadius * 2.0
                )
                layer.fill(Path(ellipseIn: dotRect), with: .color(pillFillColor))

                if geom.dotInnerWhiteRadius > 0.3 {
                    let innerRect = CGRect(
                        x: geom.dotCenter.x - geom.dotInnerWhiteRadius,
                        y: geom.dotCenter.y - geom.dotInnerWhiteRadius,
                        width: geom.dotInnerWhiteRadius * 2.0,
                        height: geom.dotInnerWhiteRadius * 2.0
                    )
                    layer.fill(Path(ellipseIn: innerRect), with: .color(dotHoleColor))
                }
            }

        case .detachedDotHold, .detachedDotFadeOut:
            let pillPath = Path(
                roundedRect: geom.pillRect,
                cornerRadius: geom.pillCornerRadius,
                style: .continuous
            )
            ctx.fill(pillPath, with: .color(pillFillColor))

            if frame.detachedDotVisible && frame.detachedDotOpacity > 0.005 && geom.dotOuterRadius > 0.3 {
                ctx.drawLayer { dotLayer in
                    dotLayer.opacity = frame.detachedDotOpacity
                    if frame.detachedDotBlur > 0.05 {
                        dotLayer.addFilter(.blur(radius: frame.detachedDotBlur))
                    }
                    let dotRect = CGRect(
                        x: geom.dotCenter.x - geom.dotOuterRadius,
                        y: geom.dotCenter.y - geom.dotOuterRadius,
                        width: geom.dotOuterRadius * 2.0,
                        height: geom.dotOuterRadius * 2.0
                    )
                    dotLayer.fill(Path(ellipseIn: dotRect), with: .color(pillFillColor))
                }
            }

        case .settled:
            let pillPath = Path(
                roundedRect: geom.pillRect,
                cornerRadius: geom.pillCornerRadius,
                style: .continuous
            )
            ctx.fill(pillPath, with: .color(pillFillColor))
        }
    }
}
