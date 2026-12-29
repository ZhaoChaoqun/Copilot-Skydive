import AppKit
import SwiftUI

/// Leaf SwiftUI view observing `FaceTrackingOffsetModel` ONLY for face-tracked overlays
/// so 30Hz `.offset` updates never invalidate `InkOverlayCanvasView` or untracked shapes/labels.
private struct FaceTrackedOffsetWrapper<Content: View>: View {
    let anchorID: String
    @ObservedObject var model: FaceTrackingOffsetModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        let delta = model.offset(for: anchorID)
        content()
            .offset(x: delta.width, y: delta.height)
    }
}

// MARK: - 1. Full-Screen Click-Through Ink Overlay View

internal struct InkOverlayCanvasView: View {
    @ObservedObject var state: AppState
    @ObservedObject var geometry: CanvasGeometryModel

    @State private var exitingLabels: [ExitingFloatingLabel] = []
    @State private var inkLabelAppearTimes: [String: TimeInterval] = [:]

    var body: some View {
        let canvasSize = geometry.panelFrame.size
        let desktopShapes = state.visibleDesktopShapes
        let desktopLabels = state.visibleDesktopLabels
        ZStack(alignment: .topLeading) {
            Color.clear

            ZStack(alignment: .topLeading) {
                ForEach(desktopShapes) { shape in
                    if let anchorID = shape.resolvedFaceAnchorID {
                        FaceTrackedOffsetWrapper(anchorID: anchorID, model: state.faceTrackingModel) {
                            DrawnShapeOverlayView(
                                shape: shape,
                                geometry: geometry,
                                canvasBounds: CGRect(origin: .zero, size: canvasSize)
                            )
                        }
                    } else {
                        DrawnShapeOverlayView(
                            shape: shape,
                            geometry: geometry,
                            canvasBounds: CGRect(origin: .zero, size: canvasSize)
                        )
                    }
                }
            }
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
            .animation(.easeInOut(duration: 0.16), value: state.activeExternalAppPID)

            let visibleLocalRect = geometry.localVisibleRect
            let platterLocalRects = state.visibleDesktopPlatters.map { geometry.localRect(fromCG: $0.screenRect) }
            ForEach(exitingLabels) { exiting in
                FloatingLabelBadgeView(
                    label: exiting.label,
                    canvasSize: canvasSize,
                    visibleLocalRect: visibleLocalRect,
                    platterLocalRects: platterLocalRects,
                    wipeExitStartTime: exiting.exitStartTime,
                    streamElapsedAtCancel: exiting.streamElapsedAtCancel
                )
            }
            ForEach(desktopLabels, id: \.semanticKey) { label in
                if let anchorID = label.resolvedFaceAnchorID {
                    FaceTrackedOffsetWrapper(anchorID: anchorID, model: state.faceTrackingModel) {
                        FloatingLabelBadgeView(
                            label: label,
                            canvasSize: canvasSize,
                            visibleLocalRect: visibleLocalRect,
                            platterLocalRects: platterLocalRects
                        )
                    }
                } else {
                    FloatingLabelBadgeView(
                        label: label,
                        canvasSize: canvasSize,
                        visibleLocalRect: visibleLocalRect,
                        platterLocalRects: platterLocalRects
                    )
                }
            }
            .animation(.easeInOut(duration: 0.16), value: state.activeExternalAppPID)
            .onChange(of: desktopLabels) { oldLabels, newLabels in
                handleRemovedInkLabels(oldLabels: oldLabels, newLabels: newLabels)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func handleRemovedInkLabels(oldLabels: [FloatingLabel], newLabels: [FloatingLabel]) {
        let now = Date().timeIntervalSinceReferenceDate
        for label in newLabels where label.source == .ink {
            if inkLabelAppearTimes[label.id] == nil {
                inkLabelAppearTimes[label.id] = now
            }
        }
        let liveInkKeys = Set(newLabels.filter { $0.source == .ink }.map(\.semanticKey))
        let removedInk = oldLabels.filter { old in
            old.source == .ink && !liveInkKeys.contains(old.semanticKey)
        }
        guard !removedInk.isEmpty else { return }
        let duration = InkTextPillTiming.default.wipeExitDuration
        let newSnapshots = removedInk.map { label -> ExitingFloatingLabel in
            let firstSeen = inkLabelAppearTimes.removeValue(forKey: label.id)
            let elapsedAtCancel: Double? = label.isStreaming
                ? max(0.0, now - (firstSeen ?? now))
                : nil
            return ExitingFloatingLabel(
                id: "\(label.id)_exit_\(UUID().uuidString.prefix(6))",
                label: label,
                exitStartTime: now,
                wipeDuration: duration,
                streamElapsedAtCancel: elapsedAtCancel
            )
        }
        exitingLabels.append(contentsOf: newSnapshots)
        let snapshotIDs = Set(newSnapshots.map(\.id))
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) {
            exitingLabels.removeAll { snapshotIDs.contains($0.id) }
        }
    }
}

/// Transient feedback must stay out of model screenshots even while drawings are visible.
internal struct InkOverlayEffectsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var geometry: CanvasGeometryModel

    var body: some View {
        let canvasSize = geometry.panelFrame.size
        ZStack(alignment: .topLeading) {
            Color.clear

            ForEach(state.highlights) { highlight in
                let localRect = geometry.localRect(fromCG: highlight.screenRect)
                HighlightCalloutView(
                    highlight: highlight,
                    localRect: localRect,
                    canvasBounds: CGRect(origin: .zero, size: canvasSize)
                )
            }

            let classicRipples = state.clickRipples.filter { $0.style == .classic }
            let auroraRipples = state.clickRipples.filter { $0.style == .aurora || $0.style == .spark }

            ForEach(classicRipples) { ripple in
                let localPt = geometry.localPoint(fromCG: ripple.screenPoint)
                ClickRippleView()
                    .position(x: localPt.x, y: localPt.y)
            }

            if !auroraRipples.isEmpty {
                AuroraClickEffectOverlayView(
                    ripples: auroraRipples,
                    geometry: geometry,
                    canvasSize: canvasSize
                )
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// True `width: fit-content; max-width: maxWidth` layout for floating label pills:
/// hugs short single-line text to its intrinsic width while wrapping long text cleanly at `maxWidth`.
internal struct FitContentMaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = max(1, min(proposal.width ?? maxWidth, maxWidth))
        return subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// Unified resolved layout for a desktop or canvas floating label, shared by both
/// `FloatingLabelBadgeView` rendering and `InkCloseHitTester` hover hit-testing so
/// Dock clamping, platter wrapping, and close-button hit rects stay 100% aligned.
public struct FloatingLabelResolvedLayout: Equatable, Sendable {
    public let anchor: CGPoint
    public let maxTextWidth: CGFloat
    public let estimatedSize: CGSize
    public let estimatedRect: CGRect
}

/// Original ChatGPT Skydive floating label renderer:
/// - Default `bg=off`: borderless crisp SF Pro typography with subtle dual-layer contrast shadow
///   (matches original Photo Booth `Ryan 0` / `Luke 0` aesthetic over both bright and dark windows)
/// - Optional `bg=glass` (translucent Liquid Glass pill) and `bg=dark` (fit-content rounded pill for `ink text1`)
/// - Supports all 11 Apple typography styles (`LabelFontStyle`), `emphasized`, custom pill tint, and inline `[[sf:<name>]]` symbols.
internal struct FloatingLabelBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: FloatingLabel
    let canvasSize: CGSize
    var visibleLocalRect: CGRect? = nil
    var clampToDesktopInsets: Bool = true
    var topInset: CGFloat = 0
    var platterLocalRects: [CGRect] = []
    var wipeExitStartTime: TimeInterval? = nil
    var streamElapsedAtCancel: Double? = nil

    private var isInkText: Bool {
        label.source == .ink
    }

    private var usesLightBacking: Bool {
        AnswerStyleResolver.backingTone(for: label.color) == .lightHighContrast
    }

    private var resolvedFontWeight: Font.Weight {
        if let style = label.fontStyle {
            return style.fontWeight(emphasized: label.emphasized)
        }
        if isInkText && !label.emphasized {
            // Original ChatGPT Skydive `ink text1` uses crisp Regular system typography (PingFang SC Regular / SF Pro Regular)
            return .regular
        }
        return label.emphasized ? .bold : .semibold
    }

    private var resolvedNSFontWeight: NSFont.Weight {
        if let style = label.fontStyle {
            switch style.fontWeight(emphasized: label.emphasized) {
            case .bold: return .bold
            case .semibold: return .semibold
            case .medium: return .medium
            default: return .regular
            }
        }
        if isInkText && !label.emphasized {
            return .regular
        }
        return label.emphasized ? .bold : .semibold
    }

    internal static func resolveInkPillAppearance(
        backgroundColor: String?,
        usesLightBacking: Bool
    ) -> (fill: Color, dotHole: Color, isTransparent: Bool) {
        if let rawBG = backgroundColor?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBG.isEmpty {
            let lower = rawBG.lowercased()
            switch lower {
            case "black", "黑", "黑色":
                // Pure opaque #000000 so capsule + concave metaball bridge + detached black circle merge with zero seam
                return (fill: Color.black, dotHole: Color.white, isTransparent: false)
            case "white", "白", "白色":
                return (fill: Color.white, dotHole: Color.black, isTransparent: false)
            case "clear", "transparent":
                return (fill: Color.clear, dotHole: Color.white, isTransparent: true)
            default:
                let parsed = DrawnShapeColor.parse(rawBG)
                let luma = 0.2126 * parsed.red + 0.7152 * parsed.green + 0.0722 * parsed.blue
                return (
                    fill: parsed.swiftUIColor,
                    dotHole: luma >= 0.65 ? Color.black : Color.white,
                    isTransparent: false
                )
            }
        }
        return usesLightBacking
            ? (fill: Color.white, dotHole: Color.black, isTransparent: false)
            : (fill: Color.black, dotHole: Color.white, isTransparent: false)
    }

    internal static func resolvePillColors(
        backgroundColor: String?,
        usesLightBacking: Bool
    ) -> (fill: Color, border: Color) {
        if let rawBG = backgroundColor?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBG.isEmpty {
            let lower = rawBG.lowercased()
            switch lower {
            case "black", "黑", "黑色":
                return (
                    fill: Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.92),
                    border: Color.white.opacity(0.16)
                )
            case "white", "白", "白色":
                return (
                    fill: Color.white.opacity(0.94),
                    border: Color.black.opacity(0.14)
                )
            case "clear", "transparent":
                return (fill: Color.clear, border: Color.clear)
            default:
                let parsed = DrawnShapeColor.parse(rawBG)
                let luma = 0.2126 * parsed.red + 0.7152 * parsed.green + 0.0722 * parsed.blue
                return (
                    fill: parsed.swiftUIColor.opacity(0.92),
                    border: luma >= 0.65 ? Color.black.opacity(0.14) : Color.white.opacity(0.18)
                )
            }
        }
        let fill = usesLightBacking
            ? Color.white.opacity(0.94)
            : Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.92)
        let border = usesLightBacking
            ? Color.black.opacity(0.14)
            : Color.white.opacity(0.16)
        return (fill: fill, border: border)
    }

    internal static func pillPadding(
        backing: LabelBackingStyle,
        fontSize: CGFloat,
        isMultiline: Bool = false
    ) -> (horizontal: CGFloat, vertical: CGFloat) {
        switch backing {
        case .off:
            return (0, 0)
        case .glass:
            return (
                horizontal: fontSize >= 28 ? 16 : 12,
                vertical: fontSize >= 28 ? 7 : 5
            )
        case .dark:
            return (
                horizontal: fontSize >= 48 ? 28 : (fontSize >= 28 ? 22 : 16),
                vertical: isMultiline
                    ? (fontSize >= 48 ? 18 : (fontSize >= 28 ? 14 : 11))
                    : (fontSize >= 48 ? 14 : (fontSize >= 28 ? 11 : 7))
            )
        }
    }

    internal static func isMultilineRenderedText(
        _ text: String,
        fontSize: CGFloat,
        fontName: String?,
        weight: NSFont.Weight,
        maxTextWidth: CGFloat
    ) -> Bool {
        if text.contains("\n") { return true }
        guard !text.isEmpty else { return false }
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
        let wrappedH = ceil((text as NSString).boundingRect(
            with: CGSize(width: max(24, maxTextWidth), height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        ).height)
        return wrappedH > singleLineH * 1.3
    }

    internal static func resolvedSafeLocalRect(
        canvasSize: CGSize,
        visibleLocalRect: CGRect?,
        clampToDesktopInsets: Bool
    ) -> CGRect {
        let full = CGRect(origin: .zero, size: canvasSize)
        guard clampToDesktopInsets, let visible = visibleLocalRect else {
            return full
        }
        let clipped = full.intersection(visible)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return full
        }
        return clipped
    }

    internal static func resolvedMaxTextWidth(
        for label: FloatingLabel,
        clampedX: CGFloat,
        probeY: CGFloat,
        safeRect: CGRect,
        clampToDesktopInsets: Bool,
        platterLocalRects: [CGRect]
    ) -> CGFloat {
        let pad = pillPadding(backing: label.backing, fontSize: label.fontSize)
        let pillPadH = pad.horizontal
        let probePoint = CGPoint(x: clampedX, y: probeY)
        let enclosingPlatter = platterLocalRects.last { $0.insetBy(dx: -4, dy: -4).contains(probePoint) }

        if label.anchorTopLeft {
            let rightMargin: CGFloat = clampToDesktopInsets ? 18 : 12
            let screenRightEdge = safeRect.maxX - rightMargin
            if let platter = enclosingPlatter {
                // Intersect platter right padding with `safeRect` so platters extending into a right Dock
                // never push label text past `safeRect.maxX`.
                let effectiveRightEdge = min(platter.maxX - 14, screenRightEdge)
                return max(48, effectiveRightEdge - clampedX - pillPadH * 2)
            }
            return max(48, screenRightEdge - clampedX - pillPadH * 2)
        }
        if let platter = enclosingPlatter {
            let effectiveLeft = max(platter.minX, safeRect.minX + 16)
            let effectiveRight = min(platter.maxX, safeRect.maxX - 16)
            let halfSpan = min(clampedX - effectiveLeft, effectiveRight - clampedX)
            return max(48, halfSpan * 2 - 20 - pillPadH * 2)
        }
        let halfSpan = min(clampedX - (safeRect.minX + 16), safeRect.maxX - clampedX - 16)
        return max(48, min(safeRect.width - 32, halfSpan * 2) - pillPadH * 2)
    }

    /// Pure deterministic estimate of the rendered label/pill dimensions including padding and line wrapping.
    internal static func estimatedBadgeSize(
        for label: FloatingLabel,
        maxTextWidth: CGFloat
    ) -> CGSize {
        let safeTextWidth = max(24.0, maxTextWidth)
        let logicalLines = label.text.split(separator: "\n", omittingEmptySubsequences: false)
        var totalWrappedLines = 0
        var longestLineWidth: CGFloat = 0
        for line in logicalLines {
            var lineWidth: CGFloat = 0
            for scalar in line.unicodeScalars {
                lineWidth += scalar.isASCII ? (label.fontSize * 0.60) : label.fontSize
            }
            let wrapped = max(1, Int(ceil(lineWidth / safeTextWidth)))
            totalWrappedLines += wrapped
            longestLineWidth = max(longestLineWidth, min(lineWidth, safeTextWidth))
        }
        totalWrappedLines = max(1, totalWrappedLines)
        let isMultiline = logicalLines.count > 1 || totalWrappedLines > 1
        let pad = pillPadding(backing: label.backing, fontSize: label.fontSize, isMultiline: isMultiline)
        let lineHeight = label.fontSize * 1.35
        let minWidth = min(safeTextWidth + pad.horizontal * 2.0, max(48.0, label.fontSize * 1.5 + pad.horizontal * 2.0))
        let estWidth = min(safeTextWidth + pad.horizontal * 2.0, max(minWidth, longestLineWidth + pad.horizontal * 2.0))
        let estHeight = max(24.0, CGFloat(totalWrappedLines) * lineHeight + pad.vertical * 2.0)
        return CGSize(width: estWidth, height: estHeight)
    }

    /// Single-source-of-truth pure layout resolver jointly determining platter hit, Dock/menu-bar
    /// safe width, wrapped height, and final clamped anchor. Re-evaluates wrapping height if
    /// bottom-Dock lifting moves a label into a narrower platter so rendered pills and hover hit-rects
    /// never clip beneath the Dock or disagree.
    internal static func resolveLayout(
        for label: FloatingLabel,
        canvasSize: CGSize,
        visibleLocalRect: CGRect? = nil,
        clampToDesktopInsets: Bool = true,
        topInset: CGFloat = 0,
        platterLocalRects: [CGRect] = []
    ) -> FloatingLabelResolvedLayout {
        let safeRect = resolvedSafeLocalRect(
            canvasSize: canvasSize,
            visibleLocalRect: visibleLocalRect,
            clampToDesktopInsets: clampToDesktopInsets
        )
        let rawX = CGFloat(label.x) * canvasSize.width
        let rawY = CGFloat(label.y) * canvasSize.height
        let clampedX: CGFloat = {
            if label.anchorTopLeft {
                let leftMargin: CGFloat = clampToDesktopInsets ? 12 : 8
                let minX = safeRect.minX + leftMargin
                let rightReserve: CGFloat = clampToDesktopInsets
                    ? min(160, max(48, safeRect.width - leftMargin * 2))
                    : min(96, max(36, safeRect.width - leftMargin * 2))
                let maxX = max(minX, safeRect.maxX - rightReserve)
                return min(max(minX, rawX), maxX)
            }
            let edgeMargin: CGFloat = clampToDesktopInsets ? 44 : 24
            let minX = safeRect.minX + edgeMargin
            let maxX = max(minX, safeRect.maxX - edgeMargin)
            return min(max(minX, rawX), maxX)
        }()

        let edgeV: CGFloat = clampToDesktopInsets ? 12 : 8
        func clampY(badgeHeight: CGFloat) -> CGFloat {
            if label.anchorTopLeft {
                let minY = max(topInset, safeRect.minY + edgeV)
                let maxY = max(minY, safeRect.maxY - edgeV - badgeHeight)
                return min(max(minY, rawY), maxY)
            }
            let halfH = badgeHeight * 0.5
            let minY = max(topInset + 10, safeRect.minY + max(clampToDesktopInsets ? 20 : 12, halfH + edgeV))
            let maxY = max(minY, safeRect.maxY - edgeV - halfH)
            return min(max(minY, rawY), maxY)
        }

        let probeY0 = min(max(safeRect.minY + edgeV, rawY), max(safeRect.minY + edgeV, safeRect.maxY - edgeV))
        let maxW0 = resolvedMaxTextWidth(
            for: label,
            clampedX: clampedX,
            probeY: probeY0,
            safeRect: safeRect,
            clampToDesktopInsets: clampToDesktopInsets,
            platterLocalRects: platterLocalRects
        )
        let size0 = estimatedBadgeSize(for: label, maxTextWidth: maxW0)
        let y1 = clampY(badgeHeight: size0.height)

        let maxW1 = resolvedMaxTextWidth(
            for: label,
            clampedX: clampedX,
            probeY: y1,
            safeRect: safeRect,
            clampToDesktopInsets: clampToDesktopInsets,
            platterLocalRects: platterLocalRects
        )

        let finalMaxW: CGFloat
        let finalSize: CGSize
        let finalY: CGFloat
        if abs(maxW1 - maxW0) <= 0.5 {
            finalMaxW = maxW0
            finalSize = size0
            finalY = y1
        } else {
            let size1 = estimatedBadgeSize(for: label, maxTextWidth: maxW1)
            let y2 = clampY(badgeHeight: size1.height)
            let maxW2 = resolvedMaxTextWidth(
                for: label,
                clampedX: clampedX,
                probeY: y2,
                safeRect: safeRect,
                clampToDesktopInsets: clampToDesktopInsets,
                platterLocalRects: platterLocalRects
            )
            if abs(maxW2 - maxW1) <= 0.5 {
                finalMaxW = maxW2
                finalSize = size1
                finalY = y2
            } else {
                // Break any platter-boundary 2-cycle conservatively using the narrower width so
                // rendered wrapping and clamping stay monotonically inside `safeRect`.
                let conservativeW = min(maxW1, maxW2)
                let conservativeSize = estimatedBadgeSize(for: label, maxTextWidth: conservativeW)
                finalMaxW = conservativeW
                finalSize = conservativeSize
                finalY = clampY(badgeHeight: conservativeSize.height)
            }
        }

        let estimatedRect: CGRect
        if label.anchorTopLeft {
            let rectW = min(finalSize.width, max(24.0, safeRect.maxX - clampedX))
            let rectH = min(finalSize.height, max(24.0, safeRect.maxY - finalY))
            estimatedRect = CGRect(x: clampedX, y: finalY, width: rectW, height: rectH)
        } else {
            let rectW = min(finalSize.width, max(24.0, safeRect.width))
            let rectH = min(finalSize.height, max(24.0, safeRect.height))
            let originX = min(max(safeRect.minX, clampedX - rectW * 0.5), safeRect.maxX - rectW)
            let originY = min(max(safeRect.minY, finalY - rectH * 0.5), safeRect.maxY - rectH)
            estimatedRect = CGRect(x: originX, y: originY, width: rectW, height: rectH)
        }

        return FloatingLabelResolvedLayout(
            anchor: CGPoint(x: clampedX, y: finalY),
            maxTextWidth: finalMaxW,
            estimatedSize: finalSize,
            estimatedRect: estimatedRect
        )
    }

    /// Pure, AppKit-independent anchor clamping respecting `visibleLocalRect` (excluding macOS Dock
    /// and menu bar insets) as well as estimated rendered pill height and padding so desktop
    /// `ink text1` and floating labels never clip beneath the Dock.
    internal static func clampedAnchor(
        for label: FloatingLabel,
        canvasSize: CGSize,
        visibleLocalRect: CGRect? = nil,
        clampToDesktopInsets: Bool = true,
        topInset: CGFloat = 0,
        platterLocalRects: [CGRect] = []
    ) -> CGPoint {
        resolveLayout(
            for: label,
            canvasSize: canvasSize,
            visibleLocalRect: visibleLocalRect,
            clampToDesktopInsets: clampToDesktopInsets,
            topInset: topInset,
            platterLocalRects: platterLocalRects
        ).anchor
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let textColor = AnswerStyleResolver.resolveSwiftUIColor(label.color, palette: palette)
        let isBlackText = (label.color?.lowercased() == "black")

        let layout = Self.resolveLayout(
            for: label,
            canvasSize: canvasSize,
            visibleLocalRect: visibleLocalRect,
            clampToDesktopInsets: clampToDesktopInsets,
            topInset: topInset,
            platterLocalRects: platterLocalRects
        )
        let clampedX = layout.anchor.x
        let clampedY = layout.anchor.y
        let maxTextWidth = layout.maxTextWidth
        let isMultiline = (label.backing == .dark) && Self.isMultilineRenderedText(
            label.text,
            fontSize: label.fontSize,
            fontName: label.fontName,
            weight: resolvedNSFontWeight,
            maxTextWidth: maxTextWidth
        )
        let singleLinePad = Self.pillPadding(backing: label.backing, fontSize: label.fontSize, isMultiline: false)
        let pad = Self.pillPadding(backing: label.backing, fontSize: label.fontSize, isMultiline: isMultiline)
        let pillPadH = pad.horizontal

        let resolvedFont: Font = {
            if let customName = label.fontName, !customName.isEmpty {
                return .custom(customName, size: label.fontSize).weight(resolvedFontWeight)
            }
            return .system(size: label.fontSize, weight: resolvedFontWeight, design: .default)
        }()

        let richText = FitContentMaxWidthLayout(maxWidth: maxTextWidth) {
            SFSymbolRichText.renderText(label.text)
                .font(resolvedFont)
                .foregroundStyle(textColor)
                .lineLimit(nil)
                .multilineTextAlignment(label.anchorTopLeft ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
        }

        let badge = Group {
            switch label.backing {
            case .off:
                let borderless = richText
                    .shadow(
                        color: isBlackText ? Color.white.opacity(0.85) : Color.black.opacity(0.68),
                        radius: 1.4,
                        x: 0,
                        y: 0.8
                    )
                    .shadow(
                        color: isBlackText ? Color.white.opacity(0.45) : Color.black.opacity(0.42),
                        radius: 5.5,
                        x: 0,
                        y: 2.0
                    )
                if let exitStart = wipeExitStartTime {
                    TimedWipeExitWrapper(startTime: exitStart) { borderless }
                } else {
                    borderless
                }

            case .glass:
                let glassPill = richText
                    .padding(.horizontal, pillPadH)
                    .padding(.vertical, pad.vertical)
                    .skydiveLiquidGlass(
                        cornerRadius: label.fontSize >= 28 ? 18 : 14,
                        tint: nil,
                        clearStyle: true,
                        interactive: false
                    )
                if let exitStart = wipeExitStartTime {
                    TimedWipeExitWrapper(startTime: exitStart) { glassPill }
                } else {
                    glassPill
                }

            case .dark:
                if isInkText {
                    let inkAppearance = Self.resolveInkPillAppearance(
                        backgroundColor: label.backgroundColor,
                        usesLightBacking: usesLightBacking
                    )
                    InkTextPillAnimatedView(
                        text: label.text,
                        font: resolvedFont,
                        nsFontWeight: resolvedNSFontWeight,
                        fontSize: label.fontSize,
                        fontName: label.fontName,
                        textColor: textColor,
                        pillFillColor: inkAppearance.fill,
                        dotHoleColor: inkAppearance.dotHole,
                        isTransparentBG: inkAppearance.isTransparent,
                        maxTextWidth: maxTextWidth,
                        horizontalPadding: pillPadH,
                        verticalPadding: pad.vertical,
                        singleLineVerticalPadding: singleLinePad.vertical,
                        multilineAlignment: label.anchorTopLeft ? .leading : .center,
                        isStreaming: label.isStreaming,
                        wipeExitStartTime: wipeExitStartTime,
                        streamElapsedAtCancel: streamElapsedAtCancel
                    )
                } else {
                    let pillColors = Self.resolvePillColors(
                        backgroundColor: label.backgroundColor,
                        usesLightBacking: usesLightBacking
                    )
                    let isTransparentBG = ["clear", "transparent"].contains(
                        label.backgroundColor?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    )
                    let pillRadius: CGFloat = label.fontSize >= 48 ? 26 : (label.fontSize >= 28 ? 22 : 18)
                    let staticPill = richText
                        .padding(.horizontal, pillPadH)
                        .padding(.vertical, pad.vertical)
                        .background(
                            RoundedRectangle(cornerRadius: pillRadius, style: .continuous)
                                .fill(pillColors.fill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: pillRadius, style: .continuous)
                                .strokeBorder(pillColors.border, lineWidth: 0.85)
                        )
                        .shadow(color: isTransparentBG ? Color.clear : Color.black.opacity(0.32), radius: 10, x: 0, y: 4)
                    if let exitStart = wipeExitStartTime {
                        TimedWipeExitWrapper(startTime: exitStart) { staticPill }
                    } else {
                        staticPill
                    }
                }
            }
        }

        Group {
            if label.anchorTopLeft {
                badge.offset(x: clampedX, y: clampedY)
            } else {
                badge.position(x: clampedX, y: clampedY)
            }
        }
        .animation(isInkText ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: label.fontSize)
        .animation(isInkText ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: label.color)
        .animation(isInkText ? nil : .spring(response: 0.22, dampingFraction: 0.84), value: label.text)
    }
}

// MARK: - 2. Vector & Pen Shape Overlay Views

internal struct DrawnShapeOverlayView: View {
    let shape: DrawnShape
    @ObservedObject var geometry: CanvasGeometryModel
    let canvasBounds: CGRect

    @State private var strokeProgress: CGFloat = 0.0
    @State private var fillProgress: Double = 0.0
    @State private var labelOpacity: Double = 0.0

    private static let strokeDuration: Double = 0.22
    private static let fillDuration: Double = 0.15

    private var strokeColor: Color {
        shape.color.swiftUIColor
    }

    private var effectiveFillColor: Color {
        (shape.fillColor ?? shape.color).swiftUIColor
    }

    private var roundStroke: StrokeStyle {
        StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round)
    }

    private var localBounds: CGRect {
        geometry.localRect(fromCG: shape.screenBounds)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            shapeBody

            if !shape.label.isEmpty {
                let bounds = localBounds
                let labelX = max(12, min(bounds.minX, canvasBounds.width - 180))
                let placeAbove = bounds.minY >= 38
                let labelY = placeAbove ? (bounds.minY - 34) : min(canvasBounds.height - 36, bounds.maxY + 10)

                HStack(spacing: 6) {
                    Circle()
                        .fill(strokeColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: strokeColor.opacity(0.85), radius: 4)

                    Text(shape.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassPlatter(
                    cornerRadius: 11,
                    tint: NSColor(
                        calibratedRed: shape.color.red,
                        green: shape.color.green,
                        blue: shape.color.blue,
                        alpha: 0.28
                    ),
                    interactive: false
                )
                .offset(x: labelX, y: max(10, labelY))
                .opacity(labelOpacity)
            }
        }
        .frame(width: canvasBounds.width, height: canvasBounds.height, alignment: .topLeading)
        .onAppear {
            let delay = shape.animationDelay
            let dur = shape.kind == .pen ? 0.26 : Self.strokeDuration
            withAnimation(.easeOut(duration: dur).delay(delay)) {
                strokeProgress = 1.0
            }
            withAnimation(.easeOut(duration: Self.fillDuration).delay(delay + dur * 0.78)) {
                fillProgress = 1.0
                labelOpacity = 1.0
            }
        }
    }

    @ViewBuilder
    private var shapeBody: some View {
        switch shape.kind {
        case .circle:
            let center = geometry.localPoint(fromCG: shape.center ?? CGPoint(x: shape.rect?.midX ?? 0, y: shape.rect?.midY ?? 0))
            let radius = max(8, shape.radius ?? ((shape.rect?.width ?? 120) / 2.0))
            let diameter = radius * 2.0
            ZStack {
                if shape.fillOpacity > 0.001 {
                    Circle()
                        .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                }
                if shape.hasStroke {
                    Circle()
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .rotationEffect(.degrees(-90))
                        .shadow(color: strokeColor.opacity(0.45), radius: 5)
                }
            }
            .frame(width: diameter, height: diameter)
            .position(x: center.x, y: center.y)

        case .arc:
            let center = geometry.localPoint(fromCG: shape.center ?? CGPoint(x: shape.rect?.midX ?? 0, y: shape.rect?.midY ?? 0))
            let radius = max(8, shape.radius ?? ((shape.rect?.width ?? 120) / 2.0))
            ArcVectorShape(
                center: center,
                radius: radius,
                startAngleDegrees: shape.startAngle ?? 0.0,
                endAngleDegrees: shape.endAngle ?? 180.0
            )
            .trim(from: 0, to: strokeProgress)
            .stroke(strokeColor, style: roundStroke)
            .shadow(color: strokeColor.opacity(0.42), radius: 4)

        case .rect:
            let localRect = localBounds
            let w = max(12, localRect.width)
            let h = max(12, localRect.height)
            ZStack {
                if shape.fillOpacity > 0.001 {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                }
                if shape.hasStroke {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .shadow(color: strokeColor.opacity(0.45), radius: 5)
                }
            }
            .frame(width: w, height: h)
            .position(x: localRect.minX + w / 2.0, y: localRect.minY + h / 2.0)

        case .line:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            LineVectorShape(start: start, end: end)
                .trim(from: 0, to: strokeProgress)
                .stroke(strokeColor, style: roundStroke)
                .shadow(color: strokeColor.opacity(0.42), radius: 4)

        case .arrow:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            ArrowVectorShape(start: start, end: end, headLength: max(16, shape.lineWidth * 4.0))
                .trim(from: 0, to: strokeProgress)
                .stroke(strokeColor, style: roundStroke)
                .shadow(color: strokeColor.opacity(0.45), radius: 5)

        case .polyline:
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            if localPoints.count >= 2 {
                let isClosed = shape.closed || (shape.fillColor != nil && localPoints.count >= 3)
                let vectorShape = PolylineVectorShape(
                    points: localPoints,
                    closed: isClosed,
                    smooth: shape.smooth
                )
                ZStack {
                    if isClosed && shape.fillOpacity > 0.001 {
                        vectorShape
                            .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                    }
                    if shape.hasStroke {
                        vectorShape
                            .trim(from: 0, to: strokeProgress)
                            .stroke(strokeColor, style: roundStroke)
                            .shadow(color: strokeColor.opacity(0.40), radius: 4)
                    }
                }
            }

        case .pen:
            // True hand-drawn marker ink: Catmull-Rom spline passing through every point,
            // round cap/join, rich flat pigment with subtle natural contact shadow (NO neon glow or double outline).
            // Single-point or zero-length strokes render as a filled circular dot of diameter `lineWidth`.
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            switch InkPathBuilder.resolvePenGeometry(points: localPoints, lineWidth: shape.lineWidth) {
            case .empty:
                EmptyView()
            case .dot(let center, let diameter):
                Circle()
                    .fill(strokeColor)
                    .frame(width: diameter, height: diameter)
                    .scaleEffect(max(0.01, strokeProgress))
                    .opacity(Double(strokeProgress))
                    .position(x: center.x, y: center.y)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 0.8)
            case .path(let pathPoints):
                let inkShape = CatmullRomVectorShape(points: pathPoints, closed: shape.closed)
                ZStack {
                    if shape.fillOpacity > 0.001 && (shape.closed || shape.fillColor != nil) {
                        inkShape
                            .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                    }
                    inkShape
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 0.8)
                }
            }
        }
    }
}

/// `Shape` conformers so SwiftUI `.trim(from: 0, to:)` animates stroke-by-stroke cleanly at 120fps.
private struct LineVectorShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }
}

private struct ArcVectorShape: Shape {
    let center: CGPoint
    let radius: CGFloat
    let startAngleDegrees: Double
    let endAngleDegrees: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startAngleDegrees),
            endAngle: .degrees(endAngleDegrees),
            clockwise: endAngleDegrees < startAngleDegrees
        )
        return path
    }
}

private struct PolylineVectorShape: Shape {
    let points: [CGPoint]
    let closed: Bool
    let smooth: Bool

    func path(in rect: CGRect) -> Path {
        InkPathBuilder.polylinePath(points: points, closed: closed, smooth: smooth)
    }
}

private struct CatmullRomVectorShape: Shape {
    let points: [CGPoint]
    let closed: Bool

    func path(in rect: CGRect) -> Path {
        InkPathBuilder.catmullRomPath(points: points, closed: closed)
    }
}

public enum InkPenRenderGeometry: Equatable, Sendable {
    case empty
    case dot(center: CGPoint, diameter: CGFloat)
    case path(points: [CGPoint])
}

/// Builds smooth (Catmull-Rom cubic / quadratic midpoint Bézier) or straight SwiftUI `Path`s.
public enum InkPathBuilder {
    public static let dotSpanThreshold: CGFloat = 0.5
    public static let minDotDiameter: CGFloat = 2.0

    /// Classifies a `.pen` stroke's vertices into `.empty`, `.dot` (1-point or zero-length coincident points),
    /// or `.path` (`>= 2` spatially distinct points). Shared by both rendering and `DrawnShape.screenBounds`.
    public static func resolvePenGeometry(
        points: [CGPoint],
        lineWidth: CGFloat
    ) -> InkPenRenderGeometry {
        guard let first = points.first else { return .empty }
        let hasSpan = points.dropFirst().contains { pt in
            hypot(pt.x - first.x, pt.y - first.y) >= dotSpanThreshold
        }
        if !hasSpan {
            return .dot(center: first, diameter: max(minDotDiameter, lineWidth))
        }
        return .path(points: points)
    }

    /// Circular dab path for single-point / zero-length `.pen` strokes.
    public static func dotPath(center: CGPoint, diameter: CGFloat) -> Path {
        let d = max(minDotDiameter, diameter)
        let r = d * 0.5
        return Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: d, height: d))
    }

    /// Interpolating Catmull-Rom spline converted to cubic Bézier segments so freehand `.pen`
    /// strokes pass smoothly through every control point with authentic marker feel.
    public static func catmullRomPath(points: [CGPoint], closed: Bool = false) -> Path {
        guard points.count >= 2 else { return Path() }
        if points.count == 2 {
            return Path { p in
                p.move(to: points[0])
                p.addLine(to: points[1])
            }
        }
        return Path { path in
            let n = points.count
            path.move(to: points[0])
            let segCount = closed ? n : (n - 1)
            for i in 0..<segCount {
                let p0 = closed ? points[(i - 1 + n) % n] : points[max(0, i - 1)]
                let p1 = points[i]
                let p2 = closed ? points[(i + 1) % n] : points[min(n - 1, i + 1)]
                let p3 = closed ? points[(i + 2) % n] : points[min(n - 1, i + 2)]

                let c1 = CGPoint(
                    x: p1.x + (p2.x - p0.x) / 6.0,
                    y: p1.y + (p2.y - p0.y) / 6.0
                )
                let c2 = CGPoint(
                    x: p2.x - (p3.x - p1.x) / 6.0,
                    y: p2.y - (p3.y - p1.y) / 6.0
                )
                path.addCurve(to: p2, control1: c1, control2: c2)
            }
            if closed {
                path.closeSubpath()
            }
        }
    }

    public static func polylinePath(points: [CGPoint], closed: Bool, smooth: Bool) -> Path {
        guard points.count >= 2 else { return Path() }
        return Path { path in
            if smooth && points.count >= 3 {
                if closed {
                    let n = points.count
                    let startMid = CGPoint(
                        x: (points[n - 1].x + points[0].x) * 0.5,
                        y: (points[n - 1].y + points[0].y) * 0.5
                    )
                    path.move(to: startMid)
                    for i in 0..<n {
                        let next = points[(i + 1) % n]
                        let mid = CGPoint(
                            x: (points[i].x + next.x) * 0.5,
                            y: (points[i].y + next.y) * 0.5
                        )
                        path.addQuadCurve(to: mid, control: points[i])
                    }
                    path.closeSubpath()
                } else {
                    path.move(to: points[0])
                    for i in 1..<(points.count - 1) {
                        let mid = CGPoint(
                            x: (points[i].x + points[i + 1].x) * 0.5,
                            y: (points[i].y + points[i + 1].y) * 0.5
                        )
                        path.addQuadCurve(to: mid, control: points[i])
                    }
                    path.addLine(to: points[points.count - 1])
                }
            } else {
                path.move(to: points[0])
                for pt in points.dropFirst() {
                    path.addLine(to: pt)
                }
                if closed {
                    path.closeSubpath()
                }
            }
        }
    }
}

private struct ArrowVectorShape: Shape {
    let start: CGPoint
    let end: CGPoint
    let headLength: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)

        let angle = atan2(end.y - start.y, end.x - start.x)
        let wingAngle: CGFloat = .pi / 6.2
        let p1 = CGPoint(
            x: end.x - headLength * cos(angle - wingAngle),
            y: end.y - headLength * sin(angle - wingAngle)
        )
        let p2 = CGPoint(
            x: end.x - headLength * cos(angle + wingAngle),
            y: end.y - headLength * sin(angle + wingAngle)
        )
        path.move(to: end)
        path.addLine(to: p1)
        path.move(to: end)
        path.addLine(to: p2)
        return path
    }
}

// MARK: - 3. Screen Highlight Callout & Click Ripple Views

private struct HighlightCalloutView: View {
    @Environment(\.colorScheme) private var colorScheme
    let highlight: ScreenHighlight
    let localRect: CGRect
    let canvasBounds: CGRect

    @State private var pulse = false
    @State private var appeared = false

    private let cornerRadius: CGFloat = 14

    private var strokeGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.08, green: 0.78, blue: 1.0),
                Color(red: 0.24, green: 0.50, blue: 1.0),
                Color(red: 0.58, green: 0.36, blue: 1.0)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let clampedX = max(8, min(localRect.origin.x, canvasBounds.width - max(localRect.width, 40) - 8))
        let clampedY = max(8, min(localRect.origin.y, canvasBounds.height - max(localRect.height, 40) - 8))
        let placeCaptionAbove = clampedY >= 38

        ZStack(alignment: .topLeading) {
            // Luminous highlight callout frame (vivid over both light & dark desktop windows)
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.74, blue: 1.0).opacity(pulse ? 0.14 : 0.08),
                                Color(red: 0.38, green: 0.42, blue: 1.0).opacity(pulse ? 0.11 : 0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(strokeGradient, lineWidth: 2.2)
                    .shadow(color: Color(red: 0.06, green: 0.58, blue: 0.96).opacity(pulse ? 0.58 : 0.32), radius: 9)

                CornerBracketsShape(cornerRadius: cornerRadius, armLength: min(18, min(localRect.width, localRect.height) * 0.24))
                    .stroke(
                        Color(red: 0.16, green: 0.84, blue: 1.0),
                        style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: Color(red: 0.06, green: 0.62, blue: 1.0).opacity(0.75), radius: 5)
            }
            .frame(width: max(localRect.width, 24), height: max(localRect.height, 24))
            .position(
                x: clampedX + max(localRect.width, 24) / 2.0,
                y: clampedY + max(localRect.height, 24) / 2.0
            )
            .scaleEffect(appeared ? 1.0 : 0.94)
            .opacity(appeared ? 1.0 : 0.0)

            // Top-left adaptive Liquid Glass caption pill
            if !highlight.caption.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.accentCyan)
                        .frame(width: 6, height: 6)
                        .shadow(color: palette.accentCyan.opacity(0.65), radius: 3)

                    Text(highlight.caption)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassPlatter(
                    cornerRadius: 11,
                    tint: NSColor.systemCyan.withAlphaComponent(0.10),
                    interactive: false
                )
                .offset(
                    x: clampedX,
                    y: placeCaptionAbove ? (clampedY - 32) : (clampedY + 8)
                )
                .opacity(appeared ? 1.0 : 0.0)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                appeared = true
            }
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

/// Draws four luminous rounded corner brackets around a highlight callout frame.
private struct CornerBracketsShape: Shape {
    var cornerRadius: CGFloat
    var armLength: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(cornerRadius, min(rect.width, rect.height) / 2.0)
        let arm = max(armLength, r + 4)

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))

        return path
    }
}

/// Concentric expanding luminous glass ripple rings triggered on agent clicks.
private struct ClickRippleView: View {
    @State private var expanded = false

    var body: some View {
        ZStack {
            // Outer trailing halo ring
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.78, blue: 1.0),
                            Color(red: 0.38, green: 0.44, blue: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: expanded ? 1.2 : 3.0
                )
                .frame(width: 28, height: 28)
                .scaleEffect(expanded ? 2.8 : 0.35)
                .opacity(expanded ? 0.0 : 0.92)

            // Secondary azure-cyan wave ring (visible over both light and dark windows)
            Circle()
                .stroke(Color(red: 0.14, green: 0.66, blue: 1.0).opacity(0.90), lineWidth: expanded ? 0.9 : 2.2)
                .frame(width: 22, height: 22)
                .scaleEffect(expanded ? 2.1 : 0.25)
                .opacity(expanded ? 0.0 : 0.88)

            // Inner luminous core flash
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.white.opacity(0.95),
                            Color(red: 0.12, green: 0.76, blue: 1.0).opacity(0.65),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: 14
                    )
                )
                .frame(width: 24, height: 24)
                .scaleEffect(expanded ? 1.35 : 0.4)
                .opacity(expanded ? 0.0 : 0.95)
        }
        .shadow(color: Color(red: 0.08, green: 0.64, blue: 1.0).opacity(0.62), radius: 8)
        .onAppear {
            withAnimation(.easeOut(duration: 0.85)) {
                expanded = true
            }
        }
    }
}
