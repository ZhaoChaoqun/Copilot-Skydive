import AppKit
import Combine
import SwiftUI

/// Click-through full-screen transparent panel used for luminous desktop ink highlights & click ripples.
private final class InkOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Interactive non-activating floating panel used for Answer Platter and Pinned Cards so buttons work on first click
/// without stealing keyboard focus from underlying apps or the Composer panel.
private final class InteractiveOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Observable screen frame holder so full-screen InkOverlayView accurately maps CoreGraphics coordinates after display changes.
@MainActor
public final class CanvasGeometryModel: ObservableObject {
    @Published public var panelFrame: CGRect
    @Published public var primaryScreenHeight: CGFloat

    public init(panelFrame: CGRect, primaryScreenHeight: CGFloat) {
        self.panelFrame = panelFrame
        self.primaryScreenHeight = primaryScreenHeight
    }

    public func update(panelFrame: CGRect, primaryScreenHeight: CGFloat) {
        if self.panelFrame != panelFrame {
            self.panelFrame = panelFrame
        }
        if abs(self.primaryScreenHeight - primaryScreenHeight) > 0.5 {
            self.primaryScreenHeight = primaryScreenHeight
        }
    }

    /// Maps a CoreGraphics global top-left point to SwiftUI top-left coordinates inside `panelFrame`.
    public func localPoint(fromCG point: CGPoint) -> CGPoint {
        let localX = point.x - panelFrame.minX
        let localY = (panelFrame.maxY - primaryScreenHeight) + point.y
        return CGPoint(x: localX, y: localY)
    }

    /// Maps a CoreGraphics global top-left rect to SwiftUI top-left coordinates inside `panelFrame`.
    public func localRect(fromCG rect: CGRect) -> CGRect {
        let origin = localPoint(fromCG: rect.origin)
        return CGRect(origin: origin, size: rect.size)
    }
}

// MARK: - InkTracking Per-Group Hover Close Hit-Tester (Pure & Unit-Testable)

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
        displayBounds: CGRect
    ) -> CGRect {
        let localAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: label,
            canvasSize: displayBounds.size
        )
        let anchorX = displayBounds.minX + localAnchor.x
        let anchorY = displayBounds.minY + localAnchor.y
        let pad = FloatingLabelBadgeView.pillPadding(
            backing: label.backing,
            fontSize: label.fontSize
        )

        let maxBoxWidth: CGFloat = {
            if label.anchorTopLeft {
                let availableRight = max(24.0, displayBounds.maxX - anchorX)
                return min(availableRight, max(80.0, displayBounds.width - 36.0))
            }
            let halfSpan = min(localAnchor.x - 16.0, displayBounds.width - localAnchor.x - 16.0)
            return min(displayBounds.width, max(120.0, min(displayBounds.width - 32.0, halfSpan * 2.0)))
        }()

        let maxTextWidth = max(24.0, maxBoxWidth - pad.horizontal * 2.0)
        let logicalLines = label.text.split(separator: "\n", omittingEmptySubsequences: false)
        var totalWrappedLines = 0
        var longestLineWidth: CGFloat = 0
        for line in logicalLines {
            var lineWidth: CGFloat = 0
            for scalar in line.unicodeScalars {
                lineWidth += scalar.isASCII ? (label.fontSize * 0.60) : label.fontSize
            }
            let wrapped = max(1, Int(ceil(lineWidth / maxTextWidth)))
            totalWrappedLines += wrapped
            longestLineWidth = max(longestLineWidth, min(lineWidth, maxTextWidth))
        }
        totalWrappedLines = max(1, totalWrappedLines)

        let minBoxWidth = min(maxBoxWidth, max(48.0, label.fontSize * 1.5 + pad.horizontal * 2.0))
        let estW = min(maxBoxWidth, max(minBoxWidth, longestLineWidth + pad.horizontal * 2.0))
        let estH = max(28.0, CGFloat(totalWrappedLines) * (label.fontSize * 1.25) + pad.vertical * 2.0)

        if label.anchorTopLeft {
            let clampedW = min(estW, max(24.0, displayBounds.maxX - anchorX))
            let clampedH = min(estH, max(24.0, displayBounds.maxY - anchorY))
            return CGRect(x: anchorX, y: anchorY, width: clampedW, height: clampedH)
        }

        let clampedW = min(estW, max(24.0, displayBounds.width))
        let clampedH = min(estH, max(24.0, displayBounds.height))
        let originX = min(max(displayBounds.minX, anchorX - clampedW * 0.5), displayBounds.maxX - clampedW)
        let originY = min(max(displayBounds.minY, anchorY - clampedH * 0.5), displayBounds.maxY - clampedH)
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
        displayBounds: CGRect
    ) -> InkCloseTarget? {
        // 1. Prefer top-most floating labels
        for label in labels.reversed() {
            let bounds = estimatedLabelBounds(for: label, displayBounds: displayBounds)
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

@MainActor
private final class InkCloseHoverModel: ObservableObject {
    @Published var target: InkCloseTarget? = nil
    @Published var isHoveringButton: Bool = false
}

/// Coordinates the full native Desktop Canvas overlay system:
/// 1. Full-screen 100% click-through `InkOverlayPanel` (vector annotations, freehand `.pen` ink, labels, ripples)
/// 2. Lightweight interactive 24×24pt `InkClosePanel` (hover-revealed per-group/per-label `×` eraser)
/// 3. Interactive draggable `GlassPlatter` Liquid Glass backing containers (model-positioned `platter` + `label` replies)
/// 4. Standalone translucent Liquid Glass whiteboard windows (`FloatingCanvasWindow`)
/// 5. Compact interactive `PinnedCardsPanel` (right-side floating summary cards)
@MainActor
public final class DesktopCanvasPanelController {
    private let state: AppState
    private let geometry: CanvasGeometryModel

    private let inkOverlayPanel: InkOverlayPanel
    private let inkClosePanel: InteractiveOverlayPanel
    private let inkCloseModel = InkCloseHoverModel()
    private let pinnedCardsPanel: InteractiveOverlayPanel
    private let narrationCapsuleController: NarrationCapsulePanelController

    private var platterPanels: [String: InteractiveOverlayPanel] = [:]
    private var platterMoveObservers: [String: NSObjectProtocol] = [:]
    private var canvasPanels: [String: (panel: InteractiveOverlayPanel, geometry: CanvasGeometryModel)] = [:]
    private var canvasMoveObservers: [String: NSObjectProtocol] = [:]

    private var cancellables = Set<AnyCancellable>()
    private var isShown: Bool = false
    private var measuredCardsContentHeight: CGFloat = 280

    private var workspaceActivationObserver: NSObjectProtocol? = nil

    private var globalMouseMonitor: Any? = nil
    private var localMouseMonitor: Any? = nil
    private var inkCloseHideTask: Task<Void, Never>? = nil

    /// Test-only override resolving `(frame, visibleFrame)` for a given `activeCapturedDisplayID`
    /// so multi-display overlay relocation can be verified deterministically on single-display hosts.
    internal var screenFrameOverrideForTesting: ((CGDirectDisplayID) -> (frame: CGRect, visibleFrame: CGRect)?)? = nil

    internal var currentPanelFrameForTesting: CGRect { geometry.panelFrame }
    internal var inkOverlayFrameForTesting: CGRect { inkOverlayPanel.frame }

    internal enum Metrics {
        static let padX: CGFloat = 26
        static let padTop: CGFloat = 14
        static let padBottom: CGFloat = 32

        static let cardsWidth: CGFloat = 304
        static let cardsRightMargin: CGFloat = 20
        static let cardsTopInset: CGFloat = 76
        static let cardsMinHeight: CGFloat = 110
    }

    private static var canvasLevel: NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
    }

    public init(state: AppState) {
        self.state = state

        let initialScreen = (state.activeCapturedDisplayID != 0
            ? ActiveDisplayResolver.screen(forDisplayID: state.activeCapturedDisplayID)
            : nil) ?? ActiveDisplayResolver.currentActiveScreen()
        let screenFrame = initialScreen?.frame
            ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let geometry = CanvasGeometryModel(panelFrame: screenFrame, primaryScreenHeight: primaryHeight)
        self.geometry = geometry

        // 1. Full-screen click-through InkOverlayPanel
        let inkPanel = InkOverlayPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(inkPanel, ignoresMouseEvents: true, movableByBackground: false)
        let inkHost = NSHostingView(rootView: InkOverlayCanvasView(state: state, geometry: geometry))
        Self.attach(hostingView: inkHost, to: inkPanel)
        self.inkOverlayPanel = inkPanel

        // 1b. Lightweight 24×24pt interactive InkClosePanel (hover-revealed per-group/label close button)
        let closePanel = InteractiveOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: InkCloseHitTester.closeButtonSize, height: InkCloseHitTester.closeButtonSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(closePanel, ignoresMouseEvents: false, movableByBackground: false)
        closePanel.level = NSWindow.Level(rawValue: Self.canvasLevel.rawValue + 1)
        self.inkClosePanel = closePanel

        // 2. Interactive PinnedCardsPanel
        let initialCardsSize = CGSize(
            width: Metrics.cardsWidth + Metrics.padX * 2,
            height: 280 + Metrics.padTop + Metrics.padBottom
        )
        let cardsPanel = InteractiveOverlayPanel(
            contentRect: NSRect(origin: .zero, size: initialCardsSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(cardsPanel, ignoresMouseEvents: false, movableByBackground: false)
        self.pinnedCardsPanel = cardsPanel
        self.narrationCapsuleController = NarrationCapsulePanelController(state: state)

        // Attach interactive SwiftUI hosting views after `self` is initialized so callbacks can reference `self` weakly.
        let cardsHost = NSHostingView(
            rootView: PinnedCardsRootView(
                state: state,
                cardWidth: Metrics.cardsWidth,
                padX: Metrics.padX,
                padTop: Metrics.padTop,
                padBottom: Metrics.padBottom
            ) { [weak self] measuredHeight in
                Task { @MainActor [weak self] in
                    self?.handleCardsHeightChange(measuredHeight)
                }
            }
        )
        Self.attach(hostingView: cardsHost, to: cardsPanel)

        let closeHost = NSHostingView(
            rootView: InkCloseButtonView(
                model: inkCloseModel,
                onHoverButton: { [weak self] hovering in
                    Task { @MainActor [weak self] in
                        self?.handleInkCloseButtonHover(hovering)
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.performInkCloseDismiss()
                    }
                }
            )
        )
        Self.attach(hostingView: closeHost, to: inkClosePanel)

        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }

        bindState()
        installObservers()
        updateAllFrames(animated: false)
    }

    deinit {
        inkCloseHideTask?.cancel()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let token = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        for token in platterMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
        for token in canvasMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public func show() {
        isShown = true
        updateScreenGeometry()
        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }
        applyOverlaySharingType(to: inkOverlayPanel)
        applyOverlaySharingType(to: inkClosePanel)
        applyOverlaySharingType(to: pinnedCardsPanel)

        inkOverlayPanel.orderFrontRegardless()
        syncGlassPlatterPanels()
        syncFloatingCanvasPanels()
        syncCardsPanelVisibility(animated: false)
        syncInkCloseMonitor()
        narrationCapsuleController.show()
    }

    public func hide() {
        isShown = false
        narrationCapsuleController.hide()
        stopInkCloseMonitor()
        hideInkClosePanelImmediately()
        inkOverlayPanel.orderOut(nil)
        pinnedCardsPanel.orderOut(nil)
        for panel in platterPanels.values {
            panel.orderOut(nil)
        }
        for entry in canvasPanels.values {
            entry.panel.orderOut(nil)
        }
    }

    // MARK: - Panel Setup Helpers

    private static func configureBasePanel(
        _ panel: NSPanel,
        ignoresMouseEvents: Bool,
        movableByBackground: Bool
    ) {
        // Leave appearance nil so AppKit & NSGlassEffectView follow system Light/Dark Mode automatically.
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = canvasLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.isMovableByWindowBackground = movableByBackground
        panel.acceptsMouseMovedEvents = !ignoresMouseEvents
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        applyOverlaySharingType(to: panel)
    }

    private static func attach<V: View>(hostingView: NSHostingView<V>, to panel: NSPanel) {
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: panel.frame.size)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
    }

    // MARK: - Reactive State Binding & Observers

    private func bindState() {
        Publishers.MergeMany(
            state.$glassPlatters.map { _ in () }.eraseToAnyPublisher(),
            state.$activeExternalAppPID.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncGlassPlatterPanels()
                self?.syncInkCloseMonitor()
            }
        }
        .store(in: &cancellables)

        Publishers.Merge(
            state.$drawnShapes.map { _ in () }.eraseToAnyPublisher(),
            state.$floatingLabels.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncInkCloseMonitor()
            }
        }
        .store(in: &cancellables)

        state.$floatingCanvases
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncFloatingCanvasPanels()
                }
            }
            .store(in: &cancellables)

        state.$pinnedCards
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncCardsPanelVisibility(animated: true)
                }
            }
            .store(in: &cancellables)

        Publishers.Merge(
            state.$highlights.map { !$0.isEmpty }.eraseToAnyPublisher(),
            state.$clickRipples.map { !$0.isEmpty }.eraseToAnyPublisher()
        )
        .filter { $0 }
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateScreenGeometry()
            }
        }
        .store(in: &cancellables)

        state.$activeCapturedDisplayID
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hideInkClosePanelImmediately()
                    self.updateAllFrames(animated: false)
                    self.syncGlassPlatterPanels()
                    self.syncInkCloseMonitor()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateAllFrames(animated: false)
                }
            }
            .store(in: &cancellables)
    }

    private func installObservers() {
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            let name = app.localizedName
            Task { @MainActor [weak self] in
                self?.handleExternalAppActivation(pid: pid, bundleID: bundleID, name: name)
            }
        }
    }

    // MARK: - Layout & Visibility Synchronization

    private func activeScreen() -> NSScreen? {
        if state.activeCapturedDisplayID != 0,
           let capturedScreen = ActiveDisplayResolver.screen(forDisplayID: state.activeCapturedDisplayID) {
            return capturedScreen
        }
        return ActiveDisplayResolver.currentActiveScreen()
    }

    private func resolvedScreenFrame() -> CGRect {
        if let override = screenFrameOverrideForTesting?(state.activeCapturedDisplayID) {
            return override.frame
        }
        return activeScreen()?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
    }

    private func resolvedVisibleFrame() -> NSRect {
        if let override = screenFrameOverrideForTesting?(state.activeCapturedDisplayID) {
            return override.visibleFrame
        }
        return activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
    }

    public func alignToActiveScreen(animated: Bool = false) {
        updateAllFrames(animated: animated)
    }

    private func updateScreenGeometry() {
        let screenFrame = resolvedScreenFrame()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        geometry.update(panelFrame: screenFrame, primaryScreenHeight: primaryHeight)
        if inkOverlayPanel.frame != screenFrame {
            inkOverlayPanel.setFrame(screenFrame, display: true)
        }
    }

    private func updateAllFrames(animated: Bool) {
        updateScreenGeometry()
        layoutCardsPanel(animated: animated)
        narrationCapsuleController.alignToActiveScreen(animated: animated)
    }

    private func shouldShowPinnedCards() -> Bool {
        isShown && !state.pinnedCards.isEmpty
    }

    private func resolveCurrentExternalAppPID() -> pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication,
           !ExternalAppTracker.shared.isSelfApp(
               pid: front.processIdentifier,
               bundleID: front.bundleIdentifier,
               name: front.localizedName
           ) {
            return front.processIdentifier
        }
        if let lastExternal = ExternalAppTracker.shared.lastExternalApp(), lastExternal.pid > 0 {
            return lastExternal.pid
        }
        return nil
    }

    private func syncCardsPanelVisibility(animated: Bool) {
        if shouldShowPinnedCards() {
            updateScreenGeometry()
            layoutCardsPanel(animated: animated && pinnedCardsPanel.isVisible)
            if !pinnedCardsPanel.isVisible {
                applyOverlaySharingType(to: pinnedCardsPanel)
                pinnedCardsPanel.orderFrontRegardless()
            }
        } else if pinnedCardsPanel.isVisible {
            pinnedCardsPanel.orderOut(nil)
        }
    }

    private func handleExternalAppActivation(pid: pid_t, bundleID: String?, name: String?) {
        // Update `windowAtAttachment` active external PID for all attached shapes/labels/platters.
        if pid > 0 && !ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: name) {
            if state.activeExternalAppPID != pid {
                state.activeExternalAppPID = pid
            }
            hideInkClosePanelImmediately()
        }
    }

    private func handleCardsHeightChange(_ height: CGFloat) {
        let visible = resolvedVisibleFrame()
        let maxHeight = max(240, visible.height - Metrics.cardsTopInset - 36)
        let clamped = min(max(height, Metrics.cardsMinHeight), maxHeight)
        guard abs(clamped - measuredCardsContentHeight) > 1.5 else { return }
        measuredCardsContentHeight = clamped
        if shouldShowPinnedCards() {
            layoutCardsPanel(animated: pinnedCardsPanel.isVisible)
        }
    }

    // MARK: - InkTracking Hover Close Panel (`InkClosePanel`)

    private func syncInkCloseMonitor() {
        let hasTargets = isShown && (!state.visibleDesktopShapes.isEmpty || !state.visibleDesktopLabels.isEmpty)
        if hasTargets {
            startInkCloseMonitorIfNeeded()
        } else {
            stopInkCloseMonitor()
            hideInkClosePanelImmediately()
        }
    }

    private func startInkCloseMonitorIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateInkCloseHoverAtCurrentCursor()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.evaluateInkCloseHoverAtCurrentCursor()
            }
            return event
        }
    }

    private func stopInkCloseMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func evaluateInkCloseHoverAtCurrentCursor() {
        guard isShown else { return }
        let shapes = state.visibleDesktopShapes
        let labels = state.visibleDesktopLabels
        guard !shapes.isEmpty || !labels.isEmpty else {
            hideInkClosePanelImmediately()
            return
        }
        if inkCloseModel.isHoveringButton {
            inkCloseHideTask?.cancel()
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

        if let hit = InkCloseHitTester.hitTest(
            cursorCGPoint: cursorCG,
            shapes: shapes,
            labels: labels,
            displayBounds: screenBoundsCG
        ) {
            inkCloseHideTask?.cancel()
            inkCloseHideTask = nil
            inkCloseModel.target = hit
            let centerCG = InkCloseHitTester.closeButtonCenterCG(for: hit.bounds, displayBounds: screenBoundsCG)
            let centerAppKit = CGPoint(x: centerCG.x, y: primaryHeight - centerCG.y)
            let sz = InkCloseHitTester.closeButtonSize
            let frame = NSRect(x: round(centerAppKit.x - sz * 0.5), y: round(centerAppKit.y - sz * 0.5), width: sz, height: sz)
            inkClosePanel.setFrame(frame, display: true)
            if !inkClosePanel.isVisible {
                inkClosePanel.alphaValue = 0.0
                applyOverlaySharingType(to: inkClosePanel)
                inkClosePanel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    inkClosePanel.animator().alphaValue = 1.0
                }
            } else if inkClosePanel.alphaValue < 0.99 {
                inkClosePanel.alphaValue = 1.0
            }
        } else if inkClosePanel.isVisible && inkCloseHideTask == nil {
            scheduleInkCloseHide()
        }
    }

    private func handleInkCloseButtonHover(_ hovering: Bool) {
        inkCloseModel.isHoveringButton = hovering
        if hovering {
            inkCloseHideTask?.cancel()
            inkCloseHideTask = nil
        } else {
            scheduleInkCloseHide()
        }
    }

    private func scheduleInkCloseHide() {
        inkCloseHideTask?.cancel()
        inkCloseHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled, !self.inkCloseModel.isHoveringButton else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                self.inkClosePanel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.inkCloseModel.isHoveringButton else { return }
                    self.inkClosePanel.orderOut(nil)
                    self.inkClosePanel.alphaValue = 1.0
                    self.inkCloseModel.target = nil
                }
            })
        }
    }

    private func hideInkClosePanelImmediately() {
        inkCloseHideTask?.cancel()
        inkCloseHideTask = nil
        inkCloseModel.isHoveringButton = false
        inkCloseModel.target = nil
        if inkClosePanel.isVisible {
            inkClosePanel.orderOut(nil)
            inkClosePanel.alphaValue = 1.0
        }
    }

    private func performInkCloseDismiss() {
        guard let target = inkCloseModel.target else { return }
        switch target {
        case .shapeGroup(_, let ids, _):
            state.removeShapes(ids: Set(ids))
        case .label(let id, _):
            _ = state.removeFloatingLabel(id: id)
            state.onFloatingLabelDismissed?(id)
        }
        hideInkClosePanelImmediately()
    }

    // MARK: - Draggable Liquid Glass Backing Platters (`platter`)

    private func cgRectToAppKit(_ cgRect: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        return NSRect(
            x: cgRect.minX,
            y: primaryHeight - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    private func appKitRectToCG(_ appKitRect: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        return CGRect(
            x: appKitRect.minX,
            y: primaryHeight - appKitRect.maxY,
            width: appKitRect.width,
            height: appKitRect.height
        )
    }

    private func syncGlassPlatterPanels() {
        guard isShown else {
            for panel in platterPanels.values { panel.orderOut(nil) }
            return
        }
        let visible = state.visibleDesktopPlatters
        let visibleIDs = Set(visible.map(\.id))

        for (id, panel) in platterPanels where !visibleIDs.contains(id) {
            panel.orderOut(nil)
            if let obs = platterMoveObservers.removeValue(forKey: id) {
                NotificationCenter.default.removeObserver(obs)
            }
            platterPanels.removeValue(forKey: id)
        }

        for platter in visible {
            let targetFrame = cgRectToAppKit(platter.screenRect)
            if let existing = platterPanels[platter.id] {
                if abs(existing.frame.width - targetFrame.width) > 1.0
                    || abs(existing.frame.height - targetFrame.height) > 1.0
                    || abs(existing.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.frame.minY - targetFrame.minY) > 1.0 {
                    existing.setFrame(targetFrame, display: true)
                }
                if !existing.isVisible {
                    applyOverlaySharingType(to: existing)
                    existing.orderFrontRegardless()
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.level = NSWindow.Level(rawValue: Self.canvasLevel.rawValue - 1)
                let platterID = platter.id
                let host = NSHostingView(
                    rootView: GlassPlatterPanelView(
                        state: state,
                        platterID: platterID,
                        onClose: { [weak self] in
                            guard let self else { return }
                            let desktopCG = self.appKitRectToCG(self.geometry.panelFrame)
                            _ = self.state.removeGlassPlatter(id: platterID, desktopBounds: desktopCG)
                        }
                    )
                )
                Self.attach(hostingView: host, to: panel)
                platterPanels[platterID] = panel
                platterMoveObservers[platterID] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: panel,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let movedPanel = self.platterPanels[platterID],
                              (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                        let newCG = self.appKitRectToCG(movedPanel.frame)
                        let desktopCG = self.appKitRectToCG(self.geometry.panelFrame)
                        self.state.moveGlassPlatter(id: platterID, toScreenOrigin: newCG.origin, desktopBounds: desktopCG)
                    }
                }
                applyOverlaySharingType(to: panel)
                panel.orderFrontRegardless()
            }
        }
    }

    // MARK: - Standalone Floating Whiteboard Canvases (`canvas` / `canvas.list`)

    private func syncFloatingCanvasPanels() {
        guard isShown else {
            for entry in canvasPanels.values { entry.panel.orderOut(nil) }
            return
        }
        let boards = state.floatingCanvases
        let activeIDs = Set(boards.map(\.id))

        for (id, entry) in canvasPanels where !activeIDs.contains(id) {
            entry.panel.orderOut(nil)
            if let obs = canvasMoveObservers.removeValue(forKey: id) {
                NotificationCenter.default.removeObserver(obs)
            }
            canvasPanels.removeValue(forKey: id)
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        for board in boards {
            let targetFrame = cgRectToAppKit(board.screenRect)
            if let existing = canvasPanels[board.id] {
                if abs(existing.panel.frame.width - targetFrame.width) > 1.0
                    || abs(existing.panel.frame.height - targetFrame.height) > 1.0
                    || abs(existing.panel.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.panel.frame.minY - targetFrame.minY) > 1.0 {
                    existing.panel.setFrame(targetFrame, display: true)
                    existing.geometry.update(panelFrame: targetFrame, primaryScreenHeight: primaryHeight)
                }
                if !existing.panel.isVisible {
                    applyOverlaySharingType(to: existing.panel)
                    existing.panel.orderFrontRegardless()
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.level = Self.canvasLevel
                let localGeo = CanvasGeometryModel(panelFrame: targetFrame, primaryScreenHeight: primaryHeight)
                let boardID = board.id
                let host = NSHostingView(
                    rootView: FloatingCanvasWindowView(
                        state: state,
                        canvasID: boardID,
                        geometry: localGeo,
                        onClear: { [weak self] in
                            guard let self else { return }
                            let ids = Set(self.state.shapes(forCanvas: boardID).map(\.id))
                            self.state.removeShapes(ids: ids)
                            self.state.clearFloatingLabels(canvasID: boardID)
                            self.state.clearGlassPlatters(canvasID: boardID)
                        },
                        onClose: { [weak self] in
                            _ = self?.state.closeFloatingCanvas(id: boardID)
                        }
                    )
                )
                Self.attach(hostingView: host, to: panel)
                canvasPanels[boardID] = (panel, localGeo)
                canvasMoveObservers[boardID] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: panel,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let entry = self.canvasPanels[boardID],
                              (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                        let ph = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
                        entry.geometry.update(panelFrame: entry.panel.frame, primaryScreenHeight: ph)
                        self.state.moveFloatingCanvas(id: boardID, toScreenRect: self.appKitRectToCG(entry.panel.frame))
                    }
                }
                applyOverlaySharingType(to: panel)
                panel.orderFrontRegardless()
            }
        }
    }

    private func layoutCardsPanel(animated: Bool) {
        let visible = resolvedVisibleFrame()
        let maxContentHeight = max(240, visible.height - Metrics.cardsTopInset - 36)
        let contentHeight = min(max(measuredCardsContentHeight, Metrics.cardsMinHeight), maxContentHeight)

        let panelWidth = Metrics.cardsWidth + Metrics.padX * 2
        let panelHeight = contentHeight + Metrics.padTop + Metrics.padBottom

        let originX = round(visible.maxX - Metrics.cardsRightMargin + Metrics.padX - panelWidth)
        let originY = round(visible.maxY - Metrics.cardsTopInset + Metrics.padTop - panelHeight)
        let targetFrame = NSRect(x: originX, y: max(visible.minY + 12, originY), width: panelWidth, height: panelHeight)

        applyFrame(targetFrame, to: pinnedCardsPanel, animated: animated)
    }

    private func applyFrame(
        _ targetFrame: NSRect,
        to panel: NSPanel,
        animated: Bool,
        onComplete: (() -> Void)? = nil
    ) {
        let current = panel.frame
        if abs(current.origin.x - targetFrame.origin.x) < 0.5 &&
            abs(current.origin.y - targetFrame.origin.y) < 0.5 &&
            abs(current.width - targetFrame.width) < 0.5 &&
            abs(current.height - targetFrame.height) < 0.5 {
            onComplete?()
            return
        }
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }, completionHandler: {
                Task { @MainActor in
                    onComplete?()
                }
            })
        } else {
            panel.setFrame(targetFrame, display: true)
            onComplete?()
        }
    }
}

// MARK: - 1. Full-Screen Click-Through Ink Overlay View

private struct InkOverlayCanvasView: View {
    @ObservedObject var state: AppState
    @ObservedObject var geometry: CanvasGeometryModel

    @State private var shapeGroupScale: CGFloat = 1.0
    @State private var shapeGroupOffset: CGSize = .zero
    @State private var shapeGroupAnchor: UnitPoint = .center
    @State private var visibleMarquee: ShapeTransformMarquee? = nil
    @State private var marqueeOpacity: Double = 0.0
    @State private var exitingLabels: [ExitingFloatingLabel] = []

    var body: some View {
        let canvasSize = geometry.panelFrame.size
        let desktopShapes = state.visibleDesktopShapes
        let desktopLabels = state.visibleDesktopLabels
        ZStack(alignment: .topLeading) {
            Color.clear

            // Drawn ink shapes group + transient dashed marching-ants marquee during `scale_shapes` / `move_shapes` / `paste_shapes`
            ZStack(alignment: .topLeading) {
                ForEach(desktopShapes) { shape in
                    let isTargeted = visibleMarquee.map { $0.targetShapeIDs?.contains(shape.id) ?? true } ?? false
                    DrawnShapeOverlayView(
                        shape: shape,
                        geometry: geometry,
                        canvasBounds: CGRect(origin: .zero, size: canvasSize)
                    )
                    .scaleEffect(isTargeted ? shapeGroupScale : 1.0, anchor: shapeGroupAnchor)
                    .offset(isTargeted ? shapeGroupOffset : .zero)
                }

                if let marquee = visibleMarquee {
                    let localRect = geometry.localRect(fromCG: marquee.newBounds)
                    ShapeSelectionMarqueeView(localRect: localRect)
                        .opacity(marqueeOpacity)
                        .scaleEffect(shapeGroupScale, anchor: shapeGroupAnchor)
                        .offset(shapeGroupOffset)
                }
            }
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
            .animation(.easeInOut(duration: 0.16), value: state.activeExternalAppPID)
            .onChange(of: state.activeShapeMarquee) { _, newValue in
                handleMarqueeChange(newValue, canvasSize: canvasSize)
            }

            ForEach(state.highlights) { highlight in
                let localRect = geometry.localRect(fromCG: highlight.screenRect)
                HighlightCalloutView(
                    highlight: highlight,
                    localRect: localRect,
                    canvasBounds: CGRect(origin: .zero, size: canvasSize)
                )
            }

            ForEach(state.clickRipples) { ripple in
                let localPt = geometry.localPoint(fromCG: ripple.screenPoint)
                ClickRippleView()
                    .position(x: localPt.x, y: localPt.y)
            }

            let platterLocalRects = state.visibleDesktopPlatters.map { geometry.localRect(fromCG: $0.screenRect) }
            ForEach(exitingLabels) { exiting in
                FloatingLabelBadgeView(
                    label: exiting.label,
                    canvasSize: canvasSize,
                    platterLocalRects: platterLocalRects,
                    wipeExitStartTime: exiting.exitStartTime
                )
            }
            ForEach(desktopLabels) { label in
                FloatingLabelBadgeView(
                    label: label,
                    canvasSize: canvasSize,
                    platterLocalRects: platterLocalRects
                )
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
        let liveIDs = Set(newLabels.map(\.id))
        let removedInk = oldLabels.filter { old in
            !liveIDs.contains(old.id) && old.id.lowercased().hasPrefix("ink_text_")
        }
        guard !removedInk.isEmpty else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let duration = InkTextPillTiming.default.wipeExitDuration
        let newSnapshots = removedInk.map { label in
            ExitingFloatingLabel(
                id: "\(label.id)_exit_\(UUID().uuidString.prefix(6))",
                label: label,
                exitStartTime: now,
                wipeDuration: duration
            )
        }
        exitingLabels.append(contentsOf: newSnapshots)
        let snapshotIDs = Set(newSnapshots.map(\.id))
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) {
            exitingLabels.removeAll { snapshotIDs.contains($0.id) }
        }
    }

    private func handleMarqueeChange(_ marquee: ShapeTransformMarquee?, canvasSize: CGSize) {
        if let marquee {
            let oldLocal = geometry.localRect(fromCG: marquee.oldBounds)
            let newLocal = geometry.localRect(fromCG: marquee.newBounds)
            let safeW = max(1.0, canvasSize.width)
            let safeH = max(1.0, canvasSize.height)
            let anchor = UnitPoint(x: newLocal.midX / safeW, y: newLocal.midY / safeH)
            let startScale = marquee.factor > 0.01 ? (1.0 / marquee.factor) : 1.0
            let startOffset = CGSize(width: oldLocal.midX - newLocal.midX, height: oldLocal.midY - newLocal.midY)

            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) {
                visibleMarquee = marquee
                shapeGroupAnchor = anchor
                shapeGroupScale = startScale
                shapeGroupOffset = startOffset
                marqueeOpacity = 0.0
            }

            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.14)) {
                    marqueeOpacity = 1.0
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                    shapeGroupScale = 1.0
                    shapeGroupOffset = .zero
                }
            }
        } else {
            withAnimation(.easeOut(duration: 0.24)) {
                marqueeOpacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                if state.activeShapeMarquee == nil {
                    visibleMarquee = nil
                }
            }
        }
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

/// Original ChatGPT Skydive floating label renderer:
/// - Default `bg=off`: borderless crisp SF Pro typography with subtle dual-layer contrast shadow
///   (matches original Photo Booth `Ryan 0` / `Luke 0` aesthetic over both bright and dark windows)
/// - Optional `bg=glass` (translucent Liquid Glass pill) and `bg=dark` (fit-content rounded pill for `ink text1`)
/// - Supports all 11 Apple typography styles (`LabelFontStyle`), `emphasized`, custom pill tint, and inline `[[sf:<name>]]` symbols.
internal struct FloatingLabelBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: FloatingLabel
    let canvasSize: CGSize
    var clampToDesktopInsets: Bool = true
    var topInset: CGFloat = 0
    var platterLocalRects: [CGRect] = []
    var wipeExitStartTime: TimeInterval? = nil

    private var isInkText: Bool {
        label.id.lowercased().hasPrefix("ink_text_")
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
        fontSize: CGFloat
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
                vertical: fontSize >= 48 ? 14 : (fontSize >= 28 ? 11 : 7)
            )
        }
    }

    internal static func clampedAnchor(
        for label: FloatingLabel,
        canvasSize: CGSize,
        clampToDesktopInsets: Bool = true,
        topInset: CGFloat = 0
    ) -> CGPoint {
        let rawX = CGFloat(label.x) * canvasSize.width
        let rawY = CGFloat(label.y) * canvasSize.height
        let clampedX: CGFloat = {
            if label.anchorTopLeft {
                return clampToDesktopInsets
                    ? min(max(12, rawX), max(12, canvasSize.width - 48))
                    : min(max(8, rawX), max(8, canvasSize.width - 36))
            }
            return clampToDesktopInsets
                ? min(max(44, rawX), max(44, canvasSize.width - 44))
                : min(max(24, rawX), max(24, canvasSize.width - 24))
        }()
        let clampedY: CGFloat = {
            if label.anchorTopLeft {
                let minY = max(topInset, clampToDesktopInsets ? 12 : 8)
                let maxY = max(minY, canvasSize.height - (clampToDesktopInsets ? 28 : 24))
                return min(max(minY, rawY), maxY)
            }
            let minY = max(topInset + 10, clampToDesktopInsets ? 42 : 20)
            let maxY = max(minY, canvasSize.height - (clampToDesktopInsets ? 24 : 20))
            return min(max(minY, rawY), maxY)
        }()
        return CGPoint(x: clampedX, y: clampedY)
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let textColor = AnswerStyleResolver.resolveSwiftUIColor(label.color, palette: palette)
        let isBlackText = (label.color?.lowercased() == "black")

        let anchorPoint = Self.clampedAnchor(
            for: label,
            canvasSize: canvasSize,
            clampToDesktopInsets: clampToDesktopInsets,
            topInset: topInset
        )
        let clampedX = anchorPoint.x
        let clampedY = anchorPoint.y

        let pad = Self.pillPadding(backing: label.backing, fontSize: label.fontSize)
        let pillPadH = pad.horizontal

        let enclosingPlatter = platterLocalRects.last { $0.insetBy(dx: -4, dy: -4).contains(anchorPoint) }
        let maxTextWidth: CGFloat = {
            if label.anchorTopLeft {
                if let platter = enclosingPlatter {
                    // Respect platter right padding (14pt) so multi-line replies stay neatly inside the glass platter.
                    return max(80, platter.maxX - clampedX - 14 - pillPadH * 2)
                }
                return max(120, canvasSize.width - clampedX - (clampToDesktopInsets ? 18 : 12) - pillPadH * 2)
            }
            if let platter = enclosingPlatter {
                let halfSpan = min(clampedX - platter.minX, platter.maxX - clampedX)
                return max(80, halfSpan * 2 - 20 - pillPadH * 2)
            }
            let halfSpan = min(clampedX - 16, canvasSize.width - clampedX - 16)
            return max(120, min(canvasSize.width - 32, halfSpan * 2) - pillPadH * 2)
        }()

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
                        multilineAlignment: label.anchorTopLeft ? .leading : .center,
                        wipeExitStartTime: wipeExitStartTime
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

/// Animated marching-ants dashed selection marquee with corner handles shown briefly (~0.45s)
/// during `scale_shapes`, `move_shapes`, and `paste_shapes`.
private struct ShapeSelectionMarqueeView: View {
    let localRect: CGRect

    var body: some View {
        let padded = localRect.insetBy(dx: -12, dy: -12)
        let w = max(28, padded.width)
        let h = max(28, padded.height)
        let accent = Color(red: 0.22, green: 0.84, blue: 1.0)

        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.0)) * 22.0
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.05))

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        accent.opacity(0.90),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [6, 5], dashPhase: phase)
                    )
                    .shadow(color: accent.opacity(0.45), radius: 5)

                ForEach(0..<4, id: \.self) { idx in
                    let isRight = (idx == 1 || idx == 3)
                    let isBottom = (idx == 2 || idx == 3)
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(accent, lineWidth: 1.5))
                        .frame(width: 7.5, height: 7.5)
                        .shadow(color: Color.black.opacity(0.28), radius: 2)
                        .position(x: isRight ? w : 0, y: isBottom ? h : 0)
                }
            }
            .frame(width: w, height: h)
            .position(x: padded.minX + w * 0.5, y: padded.minY + h * 0.5)
        }
    }
}

private struct DrawnShapeOverlayView: View {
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
                let vectorShape = PolylineVectorShape(
                    points: localPoints,
                    closed: shape.closed,
                    smooth: shape.smooth
                )
                ZStack {
                    if shape.closed && shape.fillOpacity > 0.001 {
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
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            if localPoints.count >= 2 {
                let inkShape = CatmullRomVectorShape(points: localPoints, closed: shape.closed)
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

/// Builds smooth (Catmull-Rom cubic / quadratic midpoint Bézier) or straight SwiftUI `Path`s.
public enum InkPathBuilder {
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

// MARK: - 2. Interactive Pinned Cards Column View

private struct PinnedCardsRootView: View {
    @ObservedObject var state: AppState
    let cardWidth: CGFloat
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat
    let onHeightMeasured: (CGFloat) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .trailing, spacing: 11) {
                ForEach(state.pinnedCards) { card in
                    PinnedCardView(card: card) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            state.removeCard(id: card.id)
                        }
                    }
                    .frame(width: cardWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if state.pinnedCards.count >= 2 {
                    ClearAllCardsChip {
                        withAnimation(.easeOut(duration: 0.22)) {
                            state.clearCards()
                        }
                    }
                    .transition(.opacity)
                }
            }
            .background(
                GeometryReader { geo in
                    Color.clear
                        .preference(key: CardsHeightPreferenceKey.self, value: geo.size.height)
                }
            )
            .padding(.leading, padX)
            .padding(.trailing, padX)
            .padding(.top, padTop)
            .padding(.bottom, padBottom)
        }
        .onPreferenceChange(CardsHeightPreferenceKey.self) { height in
            if height > 1 {
                onHeightMeasured(height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: state.pinnedCards)
    }
}

private struct PinnedCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    let card: PinnedCard
    let onClose: () -> Void

    @State private var isHoveringClose = false

    private func badgeStyle(palette: GlassPalette) -> (color: Color, icon: String) {
        switch card.badge.uppercased() {
        case "SCHEDULE":
            return (palette.accentBlue, "calendar")
        case "ACTION":
            return (palette.accentAmber, "bolt.fill")
        case "INSIGHT":
            return (palette.accentViolet, "sparkles")
        default:
            return (palette.accentGreen, "pin.fill")
        }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let style = badgeStyle(palette: palette)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: style.icon)
                        .font(.system(size: 9.5, weight: .bold))
                    Text(card.badge.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .tracking(0.5)
                }
                .foregroundStyle(style.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(style.color.opacity(palette.isDark ? 0.16 : 0.12))
                        .overlay(
                            Capsule()
                                .strokeBorder(style.color.opacity(palette.isDark ? 0.32 : 0.28), lineWidth: 0.7)
                        )
                )

                Spacer()

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isHoveringClose ? palette.primaryText : palette.iconMuted)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        isHoveringClose = hovering
                    }
                }
                .help("移除此卡片")
            }

            Text(card.title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.primaryText)
                .lineLimit(2)

            markdownText(card.body)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(palette.secondaryText)
                .lineSpacing(3.5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassPlatter(cornerRadius: 18, tint: nil, interactive: true)
    }
}

private struct ClearAllCardsChip: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                Text("清除全部")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
            .foregroundStyle(isHovering ? palette.primaryText : palette.secondaryText)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(isHovering ? palette.chipHoverFill : Color.clear)
            )
            .contentShape(Capsule())
            .liquidGlassPlatter(
                cornerRadius: 14,
                tint: nil,
                clearStyle: true,
                interactive: true
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - Shared Helpers

private struct CardsHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private func markdownText(_ raw: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    if let attributed = try? AttributedString(markdown: raw, options: options) {
        return Text(attributed)
    }
    return Text(raw)
}

// MARK: - 4. InkClosePanel Hover-Reveal Close Button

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

// MARK: - 5. Draggable Liquid Glass Backing Container (`platter`)

private struct GlassPlatterPanelView: View {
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
                        interactive: true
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

// MARK: - 6. Standalone Translucent Liquid Glass Floating Whiteboard (`canvas`)

private struct FloatingCanvasWindowView: View {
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
                    cornerRadius: 20,
                    tint: nil,
                    clearStyle: true,
                    interactive: true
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
                ForEach(labels) { label in
                    FloatingLabelBadgeView(
                        label: label,
                        canvasSize: size,
                        clampToDesktopInsets: false,
                        topInset: 34
                    )
                }
            }
            .onChange(of: labels) { oldLabels, newLabels in
                let liveIDs = Set(newLabels.map(\.id))
                let removedInk = oldLabels.filter { old in
                    !liveIDs.contains(old.id) && old.id.lowercased().hasPrefix("ink_text_")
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
