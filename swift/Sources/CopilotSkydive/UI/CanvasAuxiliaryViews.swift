import AppKit
import SwiftUI

// MARK: - 1. Draggable Liquid Glass Backing Container (`platter`)

internal struct GlassPlatterPanelView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let platterID: String
    let onClose: () -> Void

    @State private var hoveringPlatter = false
    @State private var hoveringClose = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let platter = state.glassPlatters.first(where: { $0.id == platterID })
        let radius = platter?.cornerRadius ?? 22.0
        let nsTint: NSColor? = platter?.tint.map { t in
            let luma = 0.2126 * t.red + 0.7152 * t.green + 0.0722 * t.blue
            let alpha = luma < 0.25
                ? max(0.55, min(0.84, t.alpha * 0.76))
                : max(0.18, min(0.55, t.alpha * 0.34))
            return NSColor(calibratedRed: t.red, green: t.green, blue: t.blue, alpha: alpha)
        }
        let darkVeilColor: Color? = platter?.tint.flatMap { t in
            let luma = 0.2126 * t.red + 0.7152 * t.green + 0.0722 * t.blue
            guard luma < 0.25 else { return nil }
            return Color(red: t.red, green: t.green, blue: t.blue).opacity(0.76)
        }

        ZStack(alignment: .topTrailing) {
            ZStack {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .skydiveLiquidGlass(
                        cornerRadius: radius,
                        tint: nsTint,
                        clearStyle: false,
                        interactive: true,
                        includeShadow: false
                    )
                if let darkVeilColor {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(darkVeilColor)
                        .overlay(
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.85)
                        )
                        .allowsHitTesting(false)
                }
            }

            Button(action: onClose) {
                ZStack {
                    Circle()
                        .fill(
                            palette.isDark
                                ? Color(white: 0.18, opacity: hoveringClose ? 0.96 : 0.82)
                                : Color(white: 0.96, opacity: hoveringClose ? 0.98 : 0.90)
                        )
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(hoveringClose ? palette.primaryText : palette.iconMuted)
                }
                .frame(width: 20, height: 20)
                .overlay(
                    Circle()
                        .strokeBorder(palette.isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.12), lineWidth: 0.7)
                )
                .scaleEffect(hoveringClose ? 1.08 : 1.0)
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 8)
            .opacity(hoveringPlatter || hoveringClose ? 1.0 : 0.0)
            .allowsHitTesting(hoveringPlatter || hoveringClose)
            .animation(.easeOut(duration: 0.14), value: hoveringPlatter)
            .onHover { h in
                withAnimation(.easeOut(duration: 0.12)) { hoveringClose = h }
            }
            .help("关闭毛玻璃底板")
        }
        .onHover { hoveringPlatter = $0 }
    }
}

// MARK: - 2. Standalone Translucent Liquid Glass Floating Whiteboard (`canvas`)

internal struct FloatingCanvasWindowView: View {
    internal static let cornerRadius: CGFloat = 20

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let canvasID: String
    @ObservedObject var geometry: CanvasGeometryModel
    let onClear: () -> Void
    let onClose: () -> Void

    @State private var hoveringClear = false
    @State private var hoveringClose = false
    @State private var exitingLabels: [ExitingFloatingLabel] = []

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let board = state.floatingCanvases.first(where: { $0.id == canvasID })
        let title = board?.title ?? canvasID
        let shapes = state.shapes(forCanvas: canvasID)
        let labels = state.labels(forCanvas: canvasID)
        let size = geometry.panelFrame.size

        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .skydiveLiquidGlass(
                    cornerRadius: Self.cornerRadius,
                    tint: nil,
                    clearStyle: true,
                    interactive: true,
                    includeShadow: false
                )

            // Isolated board drawings & labels
            ZStack(alignment: .topLeading) {
                ForEach(shapes) { shape in
                    DrawnShapeOverlayView(
                        shape: shape,
                        geometry: geometry,
                        canvasBounds: CGRect(origin: .zero, size: size)
                    )
                }
                ForEach(exitingLabels) { exiting in
                    FloatingLabelBadgeView(
                        label: exiting.label,
                        canvasSize: size,
                        clampToDesktopInsets: false,
                        topInset: 34,
                        wipeExitStartTime: exiting.exitStartTime
                    )
                }
                ForEach(labels, id: \.semanticKey) { label in
                    FloatingLabelBadgeView(
                        label: label,
                        canvasSize: size,
                        clampToDesktopInsets: false,
                        topInset: 34
                    )
                }
            }
            .onChange(of: labels) { oldLabels, newLabels in
                let liveInkKeys = Set(newLabels.filter { $0.source == .ink }.map(\.semanticKey))
                let removedInk = oldLabels.filter { old in
                    old.source == .ink && !liveInkKeys.contains(old.semanticKey)
                }
                guard !removedInk.isEmpty else { return }
                let now = Date().timeIntervalSinceReferenceDate
                let duration = InkTextPillTiming.default.wipeExitDuration
                let snapshots = removedInk.map { label in
                    ExitingFloatingLabel(
                        id: "\(label.id)_exit_\(UUID().uuidString.prefix(6))",
                        label: label,
                        exitStartTime: now,
                        wipeDuration: duration
                    )
                }
                exitingLabels.append(contentsOf: snapshots)
                let ids = Set(snapshots.map(\.id))
                DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) {
                    exitingLabels.removeAll { ids.contains($0.id) }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .allowsHitTesting(false)

            // Top title bar with drag handle, clear button, and close button
            HStack(spacing: 8) {
                Image(systemName: "scribble.variable")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentBlue)
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                Spacer()
                if !shapes.isEmpty || !labels.isEmpty {
                    Button(action: onClear) {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(hoveringClear ? palette.primaryText : palette.iconMuted)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(hoveringClear ? palette.controlHoverFill : palette.controlFill))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringClear = $0 }
                    .help("清空白板内容")
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(hoveringClose ? palette.primaryText : palette.iconMuted)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(hoveringClose ? palette.controlHoverFill : palette.controlFill))
                }
                .buttonStyle(.plain)
                .onHover { hoveringClose = $0 }
                .help("关闭白板窗口")
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
