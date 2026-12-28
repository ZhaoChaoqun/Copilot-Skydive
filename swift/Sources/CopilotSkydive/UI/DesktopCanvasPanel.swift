import AppKit
import Combine
import SwiftUI

/// Click-through full-screen transparent panel. Ink and transient effects use separate windows.
private final class InkOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init<Content: View>(frame: CGRect, content: Content) {
        self.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        DesktopCanvasPanelController.configureBasePanel(self, ignoresMouseEvents: true, movableByBackground: false)
        DesktopCanvasPanelController.attach(hostingView: NSHostingView(rootView: content), to: self)
    }
}

/// Interactive non-activating floating panel used for InkClose, GlassPlatter, and FloatingCanvas windows
/// so buttons and drag handles work on first click without stealing keyboard focus from underlying apps.
internal final class InteractiveOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Observable screen frame holder so full-screen InkOverlayView accurately maps CoreGraphics coordinates after display changes.
@MainActor
public final class CanvasGeometryModel: ObservableObject {
    @Published public var panelFrame: CGRect
    @Published public var visibleFrame: CGRect
    @Published public var primaryScreenHeight: CGFloat

    public init(panelFrame: CGRect, visibleFrame: CGRect? = nil, primaryScreenHeight: CGFloat) {
        self.panelFrame = panelFrame
        self.visibleFrame = visibleFrame ?? panelFrame
        self.primaryScreenHeight = primaryScreenHeight
    }

    public func update(panelFrame: CGRect, visibleFrame: CGRect? = nil, primaryScreenHeight: CGFloat) {
        let resolvedVisible = visibleFrame ?? panelFrame
        if self.panelFrame != panelFrame {
            self.panelFrame = panelFrame
        }
        if self.visibleFrame != resolvedVisible {
            self.visibleFrame = resolvedVisible
        }
        if abs(self.primaryScreenHeight - primaryScreenHeight) > 0.5 {
            self.primaryScreenHeight = primaryScreenHeight
        }
    }

    /// Converts AppKit `visibleFrame` (bottom-left origin, excluding macOS Dock and menu bar)
    /// into SwiftUI top-left local coordinates relative to `panelFrame`.
    public nonisolated static func localVisibleRect(
        panelFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let clipped = panelFrame.intersection(visibleFrame)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return CGRect(origin: .zero, size: panelFrame.size)
        }
        let leftInset = max(0, clipped.minX - panelFrame.minX)
        let topInset = max(0, panelFrame.maxY - clipped.maxY)
        return CGRect(
            x: leftInset,
            y: topInset,
            width: clipped.width,
            height: clipped.height
        )
    }

    public var localVisibleRect: CGRect {
        Self.localVisibleRect(panelFrame: panelFrame, visibleFrame: visibleFrame)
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

/// Coordinates the full native Desktop Canvas overlay system:
/// 1. Full-screen click-through panels for drawings and labels, and separately highlights and ripples
/// 2. Lightweight interactive 24×24pt `InkClosePanel` (hover-revealed per-group/per-label `×` eraser)
/// 3. Interactive draggable `GlassPlatter` Liquid Glass backing containers (model-positioned `platter` + `label` replies)
/// 4. Standalone translucent Liquid Glass whiteboard windows (`FloatingCanvasWindow`)
@MainActor
public final class DesktopCanvasPanelController {
    private let state: AppState
    private let geometry: CanvasGeometryModel

    private let inkOverlayPanel: InkOverlayPanel
    private let effectsOverlayPanel: InkOverlayPanel
    private let inkCloseController: InkCloseHoverController
    private let narrationCapsuleController: NarrationCapsulePanelController

    private var platterPanels: [GlassPlatterSemanticKey: InteractiveOverlayPanel] = [:]
    private var platterMoveObservers: [GlassPlatterSemanticKey: NSObjectProtocol] = [:]
    private var canvasPanels: [String: (panel: InteractiveOverlayPanel, geometry: CanvasGeometryModel)] = [:]
    private var canvasMoveObservers: [String: NSObjectProtocol] = [:]

    private var cancellables = Set<AnyCancellable>()
    private var isShown: Bool = false

    private var workspaceActivationObserver: NSObjectProtocol? = nil

    /// Test-only override resolving `(frame, visibleFrame)` for a given `activeCapturedDisplayID`
    /// so multi-display overlay relocation can be verified deterministically on single-display hosts.
    internal var screenFrameOverrideForTesting: ((CGDirectDisplayID) -> (frame: CGRect, visibleFrame: CGRect)?)? = nil

    internal var currentPanelFrameForTesting: CGRect { geometry.panelFrame }
    internal var inkOverlayFrameForTesting: CGRect { inkOverlayPanel.frame }
    internal var inkOverlayPanelForTesting: NSPanel { inkOverlayPanel }
    internal var effectsOverlayPanelForTesting: NSPanel { effectsOverlayPanel }
    internal var inkClosePanelForTesting: NSPanel { inkCloseController.panelForTesting }

    internal func floatingCanvasPanelForTesting(id: String) -> NSPanel? {
        canvasPanels[id]?.panel
    }

    internal func glassPlatterPanelForTesting(id: String, displayID: CGDirectDisplayID? = nil) -> NSPanel? {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let targetDisplay = normalizedDisplayID(displayID) {
            return platterPanels[GlassPlatterSemanticKey(id: normalized, displayID: targetDisplay)]
        }
        if let activeDisplay = normalizedDisplayID(state.activeCapturedDisplayID),
           let activeMatch = platterPanels[GlassPlatterSemanticKey(id: normalized, displayID: activeDisplay)] {
            return activeMatch
        }
        return platterPanels[GlassPlatterSemanticKey(id: normalized, displayID: nil)]
            ?? platterPanels.first(where: { $0.key.id == normalized })?.value
    }

    internal func dismissInkCloseTargetForTesting(_ target: InkCloseTarget) {
        if !isShown && inkCloseController.activeTargetForTesting == nil {
            inkCloseController.setActiveTargetForTesting(target, displayID: state.activeCapturedDisplayID)
        }
        inkCloseController.dismiss(target)
    }

    internal var activeInkCloseTargetForTesting: InkCloseTarget? {
        inkCloseController.activeTargetForTesting
    }

    internal func setInkCloseTargetForTesting(_ target: InkCloseTarget?, displayID: CGDirectDisplayID? = nil) {
        inkCloseController.setActiveTargetForTesting(target, displayID: displayID)
    }

    internal func syncInkCloseMonitorForTesting() {
        inkCloseController.syncMonitor()
    }

    private static var canvasLevel: NSWindow.Level {
        resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1))
    }

    public init(state: AppState) {
        self.state = state

        let initialScreen = (state.activeCapturedDisplayID != 0
            ? ActiveDisplayResolver.screen(forDisplayID: state.activeCapturedDisplayID)
            : nil) ?? ActiveDisplayResolver.currentActiveScreen()
        let screenFrame = initialScreen?.frame
            ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let screenVisibleFrame = initialScreen?.visibleFrame ?? screenFrame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let geometry = CanvasGeometryModel(
            panelFrame: screenFrame,
            visibleFrame: screenVisibleFrame,
            primaryScreenHeight: primaryHeight
        )
        self.geometry = geometry

        // ScreenCaptureKit exceptions operate on entire windows, not individual SwiftUI views.
        self.inkOverlayPanel = InkOverlayPanel(
            frame: screenFrame, content: InkOverlayCanvasView(state: state, geometry: geometry)
        )
        self.effectsOverlayPanel = InkOverlayPanel(
            frame: screenFrame, content: InkOverlayEffectsView(state: state, geometry: geometry)
        )

        // 1b. Lightweight 24×24pt interactive InkClosePanel (hover-revealed per-group/label close button)
        self.inkCloseController = InkCloseHoverController(
            state: state,
            geometry: geometry,
            level: resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue))
        )
        self.narrationCapsuleController = NarrationCapsulePanelController(state: state)

        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }

        bindState()
        installObservers()
        updateAllFrames(animated: false)
    }

    deinit {
        CaptureVisibleOverlayWindowRegistry.shared.setWindowNumbers([], for: ObjectIdentifier(self))
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        if let token = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        for token in platterMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
        for token in canvasMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
        let overlayRefs = [inkOverlayPanel, effectsOverlayPanel]
        let platterRefs = Array(platterPanels.values)
        let canvasRefs = canvasPanels.values.map(\.panel)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for p in overlayRefs { p.orderOut(nil) }
                for p in platterRefs { p.orderOut(nil) }
                for p in canvasRefs { p.orderOut(nil) }
            }
        }
    }

    public func show() {
        updateScreenGeometry()
        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }
        isShown = true
        for panel in [inkOverlayPanel, effectsOverlayPanel] {
            applyOverlaySharingType(to: panel)
            orderOverlayPanelFront(panel)
        }
        syncGlassPlatterPanels()
        syncFloatingCanvasPanels()
        syncCaptureWindows()
        inkCloseController.show()
        narrationCapsuleController.show()
    }

    public func hide() {
        isShown = false
        CaptureVisibleOverlayWindowRegistry.shared.setWindowNumbers([], for: ObjectIdentifier(self))
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        narrationCapsuleController.hide()
        inkCloseController.hide()
        inkOverlayPanel.orderOut(nil)
        effectsOverlayPanel.orderOut(nil)
        for panel in platterPanels.values {
            panel.orderOut(nil)
        }
        for entry in canvasPanels.values {
            entry.panel.orderOut(nil)
        }
    }

    // MARK: - Panel Setup Helpers

    internal static func configureBasePanel(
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

    internal static func attach<V: View>(
        hostingView: NSHostingView<V>,
        to panel: NSPanel,
        clippedCornerRadius: CGFloat? = nil
    ) {
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.frame = NSRect(origin: .zero, size: panel.frame.size)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        applyCornerClip(to: hostingView, cornerRadius: clippedCornerRadius)
    }

    internal static func applyCornerClip(to view: NSView, cornerRadius: CGFloat?) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.backgroundColor = NSColor.clear.cgColor
        if let radius = cornerRadius, radius > 0 {
            layer.cornerRadius = radius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
        } else {
            layer.cornerRadius = 0
            layer.masksToBounds = false
        }
    }

    // MARK: - Reactive State Binding & Observers

    private func bindState() {
        state.overlayDidChange
            .sink { [weak self] changes in
                guard let self, self.isShown else { return }
                if changes.contains(.platters) || changes.contains(.activeApp) {
                    self.syncGlassPlatterPanels()
                }
                if changes.contains(.canvases) { self.syncFloatingCanvasPanels() }
                self.syncCaptureWindows()
                self.inkCloseController.syncMonitor()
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
                    self.inkCloseController.hideImmediately()
                    self.updateAllFrames(animated: false)
                    self.syncGlassPlatterPanels()
                    self.syncCaptureWindows()
                    self.inkCloseController.syncMonitor()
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
            MainActor.assumeIsolated {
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

    private func resolvedScreenFrames() -> (frame: CGRect, visibleFrame: CGRect) {
        if let override = screenFrameOverrideForTesting?(state.activeCapturedDisplayID) {
            return override
        }
        if let screen = activeScreen() {
            return (frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
        let fallback = CGRect(x: 0, y: 0, width: 1512, height: 982)
        return (frame: fallback, visibleFrame: fallback)
    }

    public func alignToActiveScreen(animated: Bool = false) {
        updateAllFrames(animated: animated)
    }

    private func updateScreenGeometry() {
        let frames = resolvedScreenFrames()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frames.frame.height
        geometry.update(
            panelFrame: frames.frame,
            visibleFrame: frames.visibleFrame,
            primaryScreenHeight: primaryHeight
        )
        for panel in [inkOverlayPanel, effectsOverlayPanel] where panel.frame != frames.frame {
            panel.setFrame(frames.frame, display: true)
        }
    }

    private func updateAllFrames(animated: Bool) {
        updateScreenGeometry()
        narrationCapsuleController.alignToActiveScreen(animated: animated)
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

    private func handleExternalAppActivation(pid: pid_t, bundleID: String?, name: String?) {
        // Update `windowAtAttachment` active external PID for all attached shapes/labels/platters.
        if pid > 0 && !ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: name) {
            if state.activeExternalAppPID != pid {
                state.activeExternalAppPID = pid
            }
            inkCloseController.hideImmediately()
        }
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
        let visibleKeys = Set(visible.map(\.semanticKey))

        for (key, panel) in platterPanels where !visibleKeys.contains(key) {
            panel.orderOut(nil)
            if let obs = platterMoveObservers.removeValue(forKey: key) {
                NotificationCenter.default.removeObserver(obs)
            }
            platterPanels.removeValue(forKey: key)
        }

        for platter in visible {
            let platterKey = platter.semanticKey
            let targetFrame = cgRectToAppKit(platter.screenRect)
            if let existing = platterPanels[platterKey] {
                var needsShadowInvalidation = false
                if abs(existing.frame.width - targetFrame.width) > 1.0
                    || abs(existing.frame.height - targetFrame.height) > 1.0
                    || abs(existing.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.frame.minY - targetFrame.minY) > 1.0 {
                    existing.setFrame(targetFrame, display: true)
                    needsShadowInvalidation = true
                }
                let expectedMask = platter.cornerRadius > 0
                let expectedRadius = expectedMask ? platter.cornerRadius : 0
                if let contentView = existing.contentView,
                   abs((contentView.layer?.cornerRadius ?? 0) - expectedRadius) > 0.5
                    || (contentView.layer?.masksToBounds ?? false) != expectedMask
                    || (expectedMask && contentView.layer?.cornerCurve != .continuous) {
                    Self.applyCornerClip(to: contentView, cornerRadius: platter.cornerRadius)
                    needsShadowInvalidation = true
                }
                if needsShadowInvalidation {
                    existing.invalidateShadow()
                }
                if !existing.isVisible {
                    applyOverlaySharingType(to: existing)
                    orderOverlayPanelFront(existing)
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.hasShadow = true
                panel.level = resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 2))
                let host = NSHostingView(
                    rootView: GlassPlatterPanelView(
                        state: state,
                        platterKey: platterKey
                    )
                )
                Self.attach(hostingView: host, to: panel, clippedCornerRadius: platter.cornerRadius)
                panel.invalidateShadow()
                platterPanels[platterKey] = panel
                platterMoveObservers[platterKey] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: panel,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let movedPanel = self.platterPanels[platterKey],
                              (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                        self.inkCloseController.hideImmediately()
                        let newCG = self.appKitRectToCG(movedPanel.frame)
                        let desktopCG = self.appKitRectToCG(self.geometry.panelFrame)
                        self.state.moveGlassPlatter(
                            id: platterKey.id,
                            toScreenOrigin: newCG.origin,
                            desktopBounds: desktopCG,
                            displayID: platterKey.displayID ?? self.state.activeCapturedDisplayID
                        )
                        self.syncOwnAuxiliaryWindows()
                    }
                }
                applyOverlaySharingType(to: panel)
                orderOverlayPanelFront(panel)
            }
        }
    }

    private func syncOwnAuxiliaryWindows() {
        guard isShown else {
            SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
            return
        }
        var entries: [SkydiveOwnWindowRegistry.RegisteredWindowEntry] = []
        for panel in platterPanels.values where panel.windowNumber > 0 {
            let rectCG: CGRect? = panel.isVisible ? appKitRectToCG(panel.frame) : nil
            entries.append(.init(windowNumber: panel.windowNumber, screenRectCG: rectCG))
        }
        for entry in canvasPanels.values where entry.panel.windowNumber > 0 {
            let rectCG: CGRect? = entry.panel.isVisible ? appKitRectToCG(entry.panel.frame) : nil
            entries.append(.init(windowNumber: entry.panel.windowNumber, screenRectCG: rectCG))
        }
        SkydiveOwnWindowRegistry.shared.setWindows(entries, for: ObjectIdentifier(self))
    }

    private func syncCaptureWindows() {
        syncOwnAuxiliaryWindows()
        guard isShown else { return }
        // Boards and glass backings have their own surfaces. Their desktop labels and
        // drawings share the ink window; highlights and click feedback never do.
        var numbers = Set<Int>()
        for (panel, _) in canvasPanels.values where panel.isVisible && panel.sharingType != .none {
            numbers.insert(panel.windowNumber)
        }
        for panel in platterPanels.values where panel.isVisible && panel.sharingType != .none {
            numbers.insert(panel.windowNumber)
        }
        let hasInk = !state.visibleDesktopShapes.isEmpty
            || state.visibleDesktopLabels.contains { !$0.isStreaming && !$0.text.isEmpty }
        if hasInk, inkOverlayPanel.isVisible, inkOverlayPanel.sharingType != .none {
            numbers.insert(inkOverlayPanel.windowNumber)
        }
        CaptureVisibleOverlayWindowRegistry.shared.setWindowNumbers(numbers, for: ObjectIdentifier(self))
    }

    // MARK: - Standalone Floating Whiteboard Canvases (`canvas` / `canvas.list`)

    /// Clamps a floating canvas AppKit panel frame into the target display's `visibleFrame`
    /// (excluding menu bar and Dock) while preserving exact `(width, height)` whenever it fits.
    public nonisolated static func clampCanvasPanelFrame(_ frame: CGRect, toVisibleFrame visibleFrame: CGRect) -> CGRect {
        DesktopCanvasWindows.clampCanvasFrame(frame, toBounds: visibleFrame)
    }

    private func visibleFrame(forPanelFrame panelFrame: CGRect) -> CGRect {
        if let override = screenFrameOverrideForTesting?(state.activeCapturedDisplayID) {
            return override.visibleFrame
        }
        let center = CGPoint(x: panelFrame.midX, y: panelFrame.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing.visibleFrame
        }
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let inter = panelFrame.intersection(screen.frame)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }
        if let bestScreen {
            return bestScreen.visibleFrame
        }
        return resolvedScreenFrames().visibleFrame
    }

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
            let rawFrame = cgRectToAppKit(board.screenRect)
            let visFrame = visibleFrame(forPanelFrame: rawFrame)
            let targetFrame = Self.clampCanvasPanelFrame(rawFrame, toVisibleFrame: visFrame)
            if let existing = canvasPanels[board.id] {
                if abs(existing.panel.frame.width - targetFrame.width) > 1.0
                    || abs(existing.panel.frame.height - targetFrame.height) > 1.0
                    || abs(existing.panel.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.panel.frame.minY - targetFrame.minY) > 1.0 {
                    existing.panel.setFrame(targetFrame, display: true)
                    existing.geometry.update(panelFrame: targetFrame, visibleFrame: visFrame, primaryScreenHeight: primaryHeight)
                    existing.panel.invalidateShadow()
                }
                if !existing.panel.isVisible {
                    applyOverlaySharingType(to: existing.panel)
                    orderOverlayPanelFront(existing.panel)
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.hasShadow = true
                panel.level = Self.canvasLevel
                let localGeo = CanvasGeometryModel(
                    panelFrame: targetFrame,
                    visibleFrame: visFrame,
                    primaryScreenHeight: primaryHeight
                )
                let boardID = board.id
                let host = NSHostingView(
                    rootView: FloatingCanvasWindowView(
                        state: state,
                        canvasID: boardID,
                        geometry: localGeo,
                        onClear: { [weak self] in
                            self?.state.clearFloatingCanvasContents(id: boardID)
                        },
                        onClose: { [weak self] in
                            _ = self?.state.closeFloatingCanvas(id: boardID)
                        }
                    )
                )
                Self.attach(hostingView: host, to: panel, clippedCornerRadius: FloatingCanvasWindowView.cornerRadius)
                panel.invalidateShadow()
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
                        self.syncOwnAuxiliaryWindows()
                    }
                }
                applyOverlaySharingType(to: panel)
                orderOverlayPanelFront(panel)
            }
        }
    }
}
