import AppKit
import Combine
import SwiftUI

// MARK: - 1. InkTracking Per-Group Hover Close Hit-Tester (Pure & Unit-Testable)

public enum InkCloseTarget: Equatable, Sendable {
    case shapeGroup(key: String, shapeIDs: [UUID], bounds: CGRect)
    case label(id: String, bounds: CGRect)

    public var bounds: CGRect {
        switch self {
        case .shapeGroup(_, _, let b), .label(_, let b): return b
        }
    }

    public var tooltip: String {
        switch self {
        case .shapeGroup: return "擦除此图形"
        case .label: return "关闭此标签"
        }
    }
}

public enum InkCloseHitTester {
    public static let closeButtonSize: CGFloat = 24
    public static let hoverSlop: CGFloat = 16

    public static func clusterKey(for shape: DrawnShape) -> String {
        if let g = shape.group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            return "group:\(g.lowercased())"
        }
        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return "id:\(sid.lowercased())"
        }
        return "uuid:\(shape.id.uuidString.lowercased())"
    }

    public static func estimatedLabelBounds(
        for label: FloatingLabel,
        displayBounds: CGRect,
        visibleBounds: CGRect? = nil
    ) -> CGRect {
        let visibleLocalRect: CGRect? = visibleBounds.map { vb in
            CGRect(
                x: vb.minX - displayBounds.minX,
                y: vb.minY - displayBounds.minY,
                width: vb.width,
                height: vb.height
            )
        }
        let localAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: label,
            canvasSize: displayBounds.size,
            visibleLocalRect: visibleLocalRect
        )
        let safeLocalRect = FloatingLabelBadgeView.resolvedSafeLocalRect(
            canvasSize: displayBounds.size,
            visibleLocalRect: visibleLocalRect,
            clampToDesktopInsets: true
        )
        let safeBounds = CGRect(
            x: displayBounds.minX + safeLocalRect.minX,
            y: displayBounds.minY + safeLocalRect.minY,
            width: safeLocalRect.width,
            height: safeLocalRect.height
        )
        let anchorX = displayBounds.minX + localAnchor.x
        let anchorY = displayBounds.minY + localAnchor.y
        let pad = FloatingLabelBadgeView.pillPadding(
            backing: label.backing,
            fontSize: label.fontSize
        )

        let maxTextWidth = FloatingLabelBadgeView.resolvedMaxTextWidth(
            for: label,
            clampedX: localAnchor.x,
            probeY: localAnchor.y,
            safeRect: safeLocalRect,
            clampToDesktopInsets: true,
            platterLocalRects: []
        )
        let maxBoxWidth = maxTextWidth + pad.horizontal * 2.0
        let estSize = FloatingLabelBadgeView.estimatedBadgeSize(for: label, maxTextWidth: maxTextWidth)
        let estW = min(maxBoxWidth, estSize.width)
        let estH = max(28.0, estSize.height)

        if label.anchorTopLeft {
            let clampedW = min(estW, max(24.0, safeBounds.maxX - anchorX))
            let clampedH = min(estH, max(24.0, safeBounds.maxY - anchorY))
            return CGRect(x: anchorX, y: anchorY, width: clampedW, height: clampedH)
        }

        let clampedW = min(estW, max(24.0, safeBounds.width))
        let clampedH = min(estH, max(24.0, safeBounds.height))
        let originX = min(max(safeBounds.minX, anchorX - clampedW * 0.5), safeBounds.maxX - clampedW)
        let originY = min(max(safeBounds.minY, anchorY - clampedH * 0.5), safeBounds.maxY - clampedH)
        return CGRect(x: originX, y: originY, width: clampedW, height: clampedH)
    }

    public static func closeButtonCenterCG(for bounds: CGRect, displayBounds: CGRect) -> CGPoint {
        let half = closeButtonSize * 0.5
        let rawX = bounds.maxX + 6
        let rawY = bounds.minY - 6
        let minX = displayBounds.minX + half + 6
        let maxX = max(minX, displayBounds.maxX - half - 6)
        let minY = displayBounds.minY + half + 30
        let maxY = max(minY, displayBounds.maxY - half - 6)
        return CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
    }

    public static func hitTest(
        cursorCGPoint: CGPoint,
        shapes: [DrawnShape],
        labels: [FloatingLabel],
        displayBounds: CGRect,
        visibleBounds: CGRect? = nil
    ) -> InkCloseTarget? {
        // 1. Prefer top-most floating labels
        for label in labels.reversed() {
            let bounds = estimatedLabelBounds(
                for: label,
                displayBounds: displayBounds,
                visibleBounds: visibleBounds
            )
            let closeCenter = closeButtonCenterCG(for: bounds, displayBounds: displayBounds)
            let closeRect = CGRect(
                x: closeCenter.x - closeButtonSize * 0.75,
                y: closeCenter.y - closeButtonSize * 0.75,
                width: closeButtonSize * 1.5,
                height: closeButtonSize * 1.5
            )
            if bounds.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) || closeRect.contains(cursorCGPoint) {
                return .label(id: label.id, bounds: bounds)
            }
        }

        // 2. Cluster shapes by group / shapeID / single UUID (preserving z-order, most recent group wins)
        var order: [String] = []
        var groupedIDs: [String: [UUID]] = [:]
        var groupedBounds: [String: CGRect] = [:]
        for shape in shapes {
            let key = clusterKey(for: shape)
            if groupedIDs[key] == nil {
                order.append(key)
                groupedIDs[key] = [shape.id]
                groupedBounds[key] = shape.screenBounds
            } else {
                groupedIDs[key]?.append(shape.id)
                if let prev = groupedBounds[key] {
                    groupedBounds[key] = prev.union(shape.screenBounds)
                }
            }
        }

        for key in order.reversed() {
            guard let ids = groupedIDs[key], let bounds = groupedBounds[key] else { continue }
            let closeCenter = closeButtonCenterCG(for: bounds, displayBounds: displayBounds)
            let closeRect = CGRect(
                x: closeCenter.x - closeButtonSize * 0.75,
                y: closeCenter.y - closeButtonSize * 0.75,
                width: closeButtonSize * 1.5,
                height: closeButtonSize * 1.5
            )
            if bounds.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) || closeRect.contains(cursorCGPoint) {
                return .shapeGroup(key: key, shapeIDs: ids, bounds: bounds)
            }
        }
        return nil
    }
}

// MARK: - 2. InkClose Hover Model & Panel Controller

@MainActor
private final class InkCloseHoverModel: ObservableObject {
    @Published var target: InkCloseTarget? = nil
    @Published var isHoveringButton: Bool = false
}

/// Manages the lightweight 24×24pt interactive hover-close `×` panel (`InkClosePanel`),
/// its mouse-move monitors, delayed fade-out timer, and unidirectional dismissal callbacks.
@MainActor
internal final class InkCloseHoverController {
    private let state: AppState
    private let geometry: CanvasGeometryModel
    private let panel: InteractiveOverlayPanel
    private let model = InkCloseHoverModel()

    private var isShown: Bool = false
    private var globalMouseMonitor: Any? = nil
    private var localMouseMonitor: Any? = nil
    private var hideTask: Task<Void, Never>? = nil

    internal var panelForTesting: NSPanel { panel }

    internal init(state: AppState, geometry: CanvasGeometryModel, level: NSWindow.Level) {
        self.state = state
        self.geometry = geometry

        let closePanel = InteractiveOverlayPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: InkCloseHitTester.closeButtonSize,
                height: InkCloseHitTester.closeButtonSize
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DesktopCanvasPanelController.configureBasePanel(
            closePanel,
            ignoresMouseEvents: false,
            movableByBackground: false
        )
        closePanel.level = resolveOverlayWindowLevel(level)
        self.panel = closePanel

        let closeHost = NSHostingView(
            rootView: InkCloseButtonView(
                model: model,
                onHoverButton: { [weak self] hovering in
                    Task { @MainActor [weak self] in
                        self?.handleButtonHover(hovering)
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.performDismiss()
                    }
                }
            )
        )
        DesktopCanvasPanelController.attach(hostingView: closeHost, to: panel)
    }

    deinit {
        hideTask?.cancel()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        let panelRef = panel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                panelRef.orderOut(nil)
            }
        }
    }

    internal func show() {
        isShown = true
        applyOverlaySharingType(to: panel)
        syncMonitor()
    }

    internal func hide() {
        isShown = false
        stopMonitor()
        hideImmediately()
    }

    internal func syncMonitor() {
        let hasTargets = isShown && (!state.visibleDesktopShapes.isEmpty || !state.visibleDesktopLabels.isEmpty)
        if hasTargets {
            startMonitorIfNeeded()
        } else {
            stopMonitor()
            hideImmediately()
        }
    }

    internal func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        model.isHoveringButton = false
        model.target = nil
        if panel.isVisible {
            panel.orderOut(nil)
            panel.alphaValue = 1.0
        }
    }

    internal func dismiss(_ target: InkCloseTarget) {
        switch target {
        case .shapeGroup(_, let ids, _):
            let uuidSet = Set(ids)
            let canonicalIDs = Set(
                state.drawnShapes
                    .filter { uuidSet.contains($0.id) }
                    .map { shape -> String in
                        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                            return sid
                        }
                        return shape.id.uuidString
                    }
            )
            state.removeShapes(ids: uuidSet)
            if !canonicalIDs.isEmpty {
                state.onShapeGroupDismissed?(canonicalIDs)
            }
        case .label(let id, _):
            _ = state.removeFloatingLabel(id: id)
            state.onFloatingLabelDismissed?(id)
        }
        hideImmediately()
    }

    private func startMonitorIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateHoverAtCurrentCursor()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.evaluateHoverAtCurrentCursor()
            }
            return event
        }
    }

    private func stopMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func evaluateHoverAtCurrentCursor() {
        guard isShown else { return }
        let shapes = state.visibleDesktopShapes
        let labels = state.visibleDesktopLabels
        guard !shapes.isEmpty || !labels.isEmpty else {
            hideImmediately()
            return
        }
        if model.isHoveringButton {
            hideTask?.cancel()
            return
        }

        let appKitMouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        let cursorCG = CGPoint(x: appKitMouse.x, y: primaryHeight - appKitMouse.y)

        let screenBoundsCG = CGRect(
            x: geometry.panelFrame.minX,
            y: primaryHeight - geometry.panelFrame.maxY,
            width: geometry.panelFrame.width,
            height: geometry.panelFrame.height
        )
        let visibleBoundsCG = CGRect(
            x: geometry.visibleFrame.minX,
            y: primaryHeight - geometry.visibleFrame.maxY,
            width: geometry.visibleFrame.width,
            height: geometry.visibleFrame.height
        )

        if let hit = InkCloseHitTester.hitTest(
            cursorCGPoint: cursorCG,
            shapes: shapes,
            labels: labels,
            displayBounds: screenBoundsCG,
            visibleBounds: visibleBoundsCG
        ) {
            hideTask?.cancel()
            hideTask = nil
            model.target = hit
            let centerCG = InkCloseHitTester.closeButtonCenterCG(for: hit.bounds, displayBounds: screenBoundsCG)
            let centerAppKit = CGPoint(x: centerCG.x, y: primaryHeight - centerCG.y)
            let sz = InkCloseHitTester.closeButtonSize
            let frame = NSRect(
                x: round(centerAppKit.x - sz * 0.5),
                y: round(centerAppKit.y - sz * 0.5),
                width: sz,
                height: sz
            )
            panel.setFrame(frame, display: true)
            if !panel.isVisible {
                panel.alphaValue = 0.0
                applyOverlaySharingType(to: panel)
                orderOverlayPanelFront(panel)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    panel.animator().alphaValue = 1.0
                }
            } else if panel.alphaValue < 0.99 {
                panel.alphaValue = 1.0
            }
        } else if panel.isVisible && hideTask == nil {
            scheduleHide()
        }
    }

    private func handleButtonHover(_ hovering: Bool) {
        model.isHoveringButton = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled, !self.model.isHoveringButton else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                self.panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.model.isHoveringButton else { return }
                    self.panel.orderOut(nil)
                    self.panel.alphaValue = 1.0
                    self.model.target = nil
                }
            })
        }
    }

    private func performDismiss() {
        guard let target = model.target else { return }
        dismiss(target)
    }
}

// MARK: - 3. InkClosePanel Hover-Reveal Close Button

private struct InkCloseButtonView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: InkCloseHoverModel
    let onHoverButton: (Bool) -> Void
    let onDismiss: () -> Void

    @State private var hovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        Button(action: onDismiss) {
            ZStack {
                Circle()
                    .fill(
                        palette.isDark
                            ? Color(white: 0.16, opacity: hovering ? 0.96 : 0.84)
                            : Color(white: 0.96, opacity: hovering ? 0.98 : 0.90)
                    )
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(hovering ? palette.primaryText : palette.secondaryText)
            }
            .frame(width: InkCloseHitTester.closeButtonSize, height: InkCloseHitTester.closeButtonSize)
            .overlay(
                Circle()
                    .strokeBorder(palette.isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 5, x: 0, y: 2)
            .scaleEffect(hovering ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
            onHoverButton(h)
        }
        .help(model.target?.tooltip ?? "擦除此图形")
    }
}
