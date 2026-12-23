import AppKit
import Combine
import SwiftUI

/// Borderless floating panel that can accept keyboard focus (for inline text composing)
/// without becoming the application's main window.
private final class FloatingKeyPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Bridges imperative focus triggers from AppKit (`ComposerPanelController`) into SwiftUI `@FocusState`.
@MainActor
private final class ComposerFocusCoordinator: ObservableObject {
    @Published var focusTick: UInt64 = 0

    func requestFocus() {
        focusTick &+= 1
    }
}

/// Coordinates multi-zone hover across the HUD surface and its top-left corner close button
/// with a brief exit grace window so moving between them never flickers (and NEVER resizes NSPanel).
@MainActor
internal final class HUDHoverCoordinator: ObservableObject {
    @Published private(set) var isHovering: Bool = false

    private var hoveredZones = Set<String>()
    private var dismissWorkItem: DispatchWorkItem?
    private let exitGraceSeconds: TimeInterval = 0.16

    func setZone(_ zone: String, hovering: Bool) {
        if hovering {
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
            hoveredZones.insert(zone)
            if !isHovering {
                isHovering = true
            }
        } else {
            hoveredZones.remove(zone)
            if hoveredZones.isEmpty {
                scheduleDismiss()
            }
        }
    }

    func setSecondaryZone(_ zone: String, hovering: Bool) {
        if hovering {
            guard isHovering else { return }
            setZone(zone, hovering: true)
        } else {
            setZone(zone, hovering: false)
        }
    }

    func setHoveringImmediately(_ hovering: Bool) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        if hovering {
            hoveredZones.insert("manual")
            isHovering = true
        } else {
            hoveredZones.removeAll()
            isHovering = false
        }
    }

    func reset() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        hoveredZones.removeAll()
        if isHovering {
            isHovering = false
        }
    }

    private func scheduleDismiss() {
        dismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hoveredZones.isEmpty else { return }
                self.isHovering = false
            }
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + exitGraceSeconds, execute: work)
    }
}

/// Pure, testable helper for resolving the user's current active display across multi-monitor setups.
public enum ActiveDisplayResolver {
    public struct ScreenDescriptor: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect
        public let displayID: CGDirectDisplayID?

        public init(
            frame: CGRect,
            visibleFrame: CGRect,
            displayID: CGDirectDisplayID? = nil
        ) {
            self.frame = frame
            self.visibleFrame = visibleFrame
            self.displayID = (displayID ?? 0) != 0 ? displayID : nil
        }
    }

    /// Resolves the index of the screen matching `displayID` (when non-zero), or `nil` if absent.
    public static func screenIndex(
        forDisplayID displayID: CGDirectDisplayID,
        screens: [ScreenDescriptor]
    ) -> Int? {
        guard displayID != 0 else { return nil }
        return screens.firstIndex(where: { $0.displayID == displayID })
    }

    /// Resolves the target screen index preferring `preferredDisplayID` when non-zero and present,
    /// falling back to the screen containing `mouseLocation` / `mainScreenIndex` / first screen.
    public static func resolvedScreenIndex(
        preferredDisplayID: CGDirectDisplayID,
        mouseLocation: CGPoint,
        screens: [ScreenDescriptor],
        mainScreenIndex: Int? = nil
    ) -> Int? {
        if let preferredIndex = screenIndex(forDisplayID: preferredDisplayID, screens: screens) {
            return preferredIndex
        }
        return activeScreenIndex(
            mouseLocation: mouseLocation,
            screens: screens,
            mainScreenIndex: mainScreenIndex
        )
    }

    /// Selects the display containing `mouseLocation` (AppKit bottom-left screen coordinates),
    /// falling back to `mainScreenIndex` and then `screens.first`.
    public static func activeScreenIndex(
        mouseLocation: CGPoint,
        screens: [ScreenDescriptor],
        mainScreenIndex: Int? = nil
    ) -> Int? {
        guard !screens.isEmpty else { return nil }
        if let exact = screens.firstIndex(where: { $0.frame.contains(mouseLocation) }) {
            return exact
        }
        if let boundary = screens.firstIndex(where: { desc in
            let f = desc.frame
            return mouseLocation.x >= f.minX && mouseLocation.x <= f.maxX &&
                   mouseLocation.y >= f.minY && mouseLocation.y <= f.maxY
        }) {
            return boundary
        }
        if let mainIdx = mainScreenIndex, screens.indices.contains(mainIdx) {
            return mainIdx
        }
        return 0
    }

    /// Returns `true` when the HUD should reposition to `activeScreen`'s top-center anchor:
    /// when never positioned, currently hidden, or sitting on a different display.
    /// Returns `false` when already visible on the same display, preserving manual drag position.
    public static func shouldRepositionToActiveScreen(
        hasPositionedOnce: Bool,
        isPanelVisible: Bool,
        currentPanelCenter: CGPoint,
        activeScreen: ScreenDescriptor
    ) -> Bool {
        if !hasPositionedOnce || !isPanelVisible {
            return true
        }
        return !activeScreen.frame.contains(currentPanelCenter)
    }

    /// Computes the default top-center anchor on a display's `visibleFrame` for the Composer HUD.
    public static func topCenterAnchor(
        for visibleFrame: CGRect,
        topMenuBarGap: CGFloat = ComposerPanelController.Metrics.topMenuBarGap,
        padTop: CGFloat = ComposerPanelController.Metrics.padTop
    ) -> CGPoint {
        CGPoint(
            x: visibleFrame.midX,
            y: visibleFrame.maxY - topMenuBarGap + padTop
        )
    }

    /// Extracts the CoreGraphics display ID (`CGDirectDisplayID`) from an `NSScreen`'s `deviceDescription`.
    @MainActor
    public static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let id = CGDirectDisplayID(num.uint32Value)
        return id != 0 ? id : nil
    }

    /// Resolves the live `NSScreen` matching `displayID` (when non-zero), or `nil` if not found.
    @MainActor
    public static func screen(
        forDisplayID displayID: CGDirectDisplayID,
        screens: [NSScreen] = NSScreen.screens
    ) -> NSScreen? {
        guard displayID != 0 else { return nil }
        return screens.first { self.displayID(for: $0) == displayID }
    }

    /// Resolves the live `NSScreen` containing `NSEvent.mouseLocation`,
    /// falling back to `NSScreen.main ?? NSScreen.screens.first`.
    @MainActor
    public static func currentActiveScreen(
        mouseLocation: CGPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens,
        mainScreen: NSScreen? = NSScreen.main
    ) -> NSScreen? {
        guard !screens.isEmpty else { return mainScreen }
        let descriptors = screens.map {
            ScreenDescriptor(frame: $0.frame, visibleFrame: $0.visibleFrame, displayID: displayID(for: $0))
        }
        let mainIdx = mainScreen.flatMap { main in screens.firstIndex(where: { $0 === main }) }
        guard let idx = activeScreenIndex(
            mouseLocation: mouseLocation,
            screens: descriptors,
            mainScreenIndex: mainIdx
        ) else {
            return mainScreen ?? screens.first
        }
        return screens[idx]
    }
}

/// Bridges drag gestures from SwiftUI into `ComposerPanelController` without retain cycles.
@MainActor
private final class HUDDragBridge {
    var originProvider: (() -> CGPoint)?
    var onDragOrigin: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
}

// MARK: - Original ChatGPT Skydive 4-State Polymorphic HUD Mode

public enum SkydiveHUDMode: Equatable, Sendable {
    /// State A: Compact frosted capsule (`Control computer` + mic) when voice is off/idle.
    case idleCapsule
    /// State B: Focused inline text input capsule (`Control computer` / `Talk or type`) with crisp 2.1pt blue focus ring.
    case composing
    /// State C: Floating 6-lobe translucent cloud orb + `Listening` / `Muted` micro-pill with solid Stop button.
    case listeningOrb
    /// State D: Luminous electric sky-blue 6-lobe cloud orb + `Working` / action micro-pill with solid Stop button.
    case workingOrb

    public static func resolve(
        phase: AgentPhase,
        isVoiceActive: Bool,
        isTextComposing: Bool,
        hasDraft: Bool
    ) -> SkydiveHUDMode {
        if isTextComposing || hasDraft {
            return .composing
        }
        switch phase {
        case .thinking, .working, .responding:
            return .workingOrb
        case .listening, .muted:
            return .listeningOrb
        case .composing:
            return .composing
        case .idle:
            return isVoiceActive ? .listeningOrb : .idleCapsule
        }
    }

    @MainActor
    public static func resolve(for state: AppState) -> SkydiveHUDMode {
        let hasDraft = !state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return resolve(
            phase: state.phase,
            isVoiceActive: state.isVoiceActive,
            isTextComposing: state.isTextComposing,
            hasDraft: hasDraft
        )
    }

    /// Resolves concise single-line text shown inside the 29pt micro-pill below the 68pt cloud orb.
    public static func statusPillText(
        phase: AgentPhase,
        isMuted: Bool,
        statusText: String = ""
    ) -> String {
        switch phase {
        case .muted:
            return "Muted"
        case .listening:
            return isMuted ? "Muted" : "Listening"
        case .working:
            let cleaned = statusText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "… ."))
            let genericPrefixes = ["就绪", "正在聆听", "正在连接", "已连接", "已静音", "完成", "思考中", "转写中", "已打断", "已中断"]
            if !cleaned.isEmpty,
               cleaned.count <= 12,
               !genericPrefixes.contains(where: { cleaned.hasPrefix($0) }) {
                return cleaned
            }
            return "Working"
        case .thinking, .responding:
            return "Working"
        case .idle, .composing:
            return isMuted ? "Muted" : "Listening"
        }
    }
}

// MARK: - ComposerPanelController (Top-Center Anchored Polymorphic Liquid Glass HUD)

@MainActor
public final class ComposerPanelController {
    private let state: AppState
    private let focusCoordinator = ComposerFocusCoordinator()
    private let hoverCoordinator = HUDHoverCoordinator()
    private let dragBridge = HUDDragBridge()
    private let panel: FloatingKeyPanel
    private let hostingView: NSHostingView<ComposerRootView>
    private var cancellables = Set<AnyCancellable>()
    private var hasPositionedOnce = false
    private var anchorTopCenter: NSPoint = .zero
    private var isProgrammaticFrameChange = false
    private var programmaticAnimationCount = 0

    /// Exact ChatGPT Skydive / MiniSkydive metrics with transparent shadow padding.
    public enum Metrics {
        public static let padX: CGFloat = 24
        public static let padTop: CGFloat = 16
        public static let padBottom: CGFloat = 24
        public static let topMenuBarGap: CGFloat = 12

        // State A: Idle compact capsule (`248 x 44pt`)
        public static let idleCapsuleWidth: CGFloat = 248
        public static let capsuleHeight: CGFloat = 44

        // State B: Focused inline text composer (`308 / 346 / 384 x 44pt`) + optional `30pt` mini cloud (`-6pt` overlap)
        public static let composingMinWidth: CGFloat = 308
        public static let composingMidWidth: CGFloat = 346
        public static let composingMaxWidth: CGFloat = 384
        public static let miniCloudDiameter: CGFloat = 30
        public static let miniCloudTopOverlap: CGFloat = 6

        // State C & D: `68pt` 6-lobe cloud orb + `29pt` overlapping (`-10pt`) liquid glass status/stop micro-pill
        public static let orbCoreDiameter: CGFloat = 68
        public static let statusPillHeight: CGFloat = 29
        public static let statusPillTopOverlap: CGFloat = 10
        public static let orbMicroContentWidth: CGFloat = 188

        // Auxiliary downward micro-pill (live transcript / error notice)
        public static let auxStripSpacing: CGFloat = 6
        public static let auxStripHeight: CGFloat = 28
        public static let auxStripWidth: CGFloat = 288

        // Corner dismiss button sizes
        public static let capsuleCloseDiameter: CGFloat = 20
        public static let orbCloseDiameter: CGFloat = 18
    }

    internal var panelFrame: NSRect { panel.frame }
    internal var currentAnchorTopCenter: NSPoint { anchorTopCenter }
    internal var hostingViewSizingOptions: NSHostingSizingOptions { hostingView.sizingOptions }
    internal var panelAppearanceName: NSAppearance.Name? { panel.appearance?.name }
    internal var panelAcceptsMouseMovedEvents: Bool { panel.acceptsMouseMovedEvents }
    internal var isHoveringControls: Bool { hoverCoordinator.isHovering }

    internal func setHoveringForTesting(_ hovering: Bool) {
        hoverCoordinator.setHoveringImmediately(hovering)
        // Intentionally never alters panelSize — hover must keep NSPanel geometry 100% invariant.
    }

    internal func handleEscapeForTesting() {
        handleEscape()
    }

    public init(state: AppState) {
        self.state = state

        let initialSize = Self.panelSize(for: state, isHovering: false)
        let panel = FloatingKeyPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Leave appearance nil so AppKit & NSGlassEffectView follow system Light/Dark Mode automatically.
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        applyOverlaySharingType(to: panel)

        var beginComposingBridge: (() -> Void)? = nil
        let rootView = ComposerRootView(
            state: state,
            focusCoordinator: focusCoordinator,
            hoverCoordinator: hoverCoordinator,
            dragBridge: dragBridge,
            onBeginComposing: { beginComposingBridge?() },
            padX: Metrics.padX,
            padTop: Metrics.padTop,
            padBottom: Metrics.padBottom
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: initialSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.panel = panel
        self.hostingView = hostingView

        beginComposingBridge = { [weak self] in
            guard let self else { return }
            if let focus = self.state.onFocusText {
                focus()
            } else {
                self.focusTextInput()
            }
        }

        dragBridge.originProvider = { [weak self] in
            self?.panel.frame.origin ?? .zero
        }
        dragBridge.onDragOrigin = { [weak self] origin in
            self?.applyUserDragOrigin(origin)
        }
        dragBridge.onDragEnd = { [weak self] in
            self?.finalizeUserDrag()
        }

        panel.onEscape = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleEscape()
            }
        }

        bindState()
        centerAtTop()
    }

    public func show() {
        repositionToActiveScreenIfNeeded(animated: false)
        applyOverlaySharingType(to: panel)
        if state.isTextComposing {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        syncComposerScreenRect(for: panel.frame, visible: true)
    }

    public var isPanelVisible: Bool { panel.isVisible }

    public func hide() {
        hoverCoordinator.reset()
        if state.isTextComposing {
            releaseFocusAndRestoreExternalApp()
        }
        panel.orderOut(nil)
        syncComposerScreenRect(for: panel.frame, visible: false)
    }

    public func toggleVisibility() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    public func focusTextInput() {
        // Record the external frontmost app BEFORE activating CopilotSkydive for text input.
        ExternalAppTracker.shared.captureFrontmostIfExternal()
        hoverCoordinator.reset()
        state.isExpanded = true
        state.isTextComposing = true
        if state.phase == .idle {
            state.phase = .composing
        }
        repositionToActiveScreenIfNeeded(animated: true)
        applyOverlaySharingType(to: panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        focusCoordinator.requestFocus()
        syncComposerScreenRect(for: panel.frame, visible: true)
    }

    /// Drops Composer key focus cleanly while keeping the floating HUD visible, and reactivates
    /// the previously active external application so subsequent screenshots target it.
    public func releaseFocusAndRestoreExternalApp() {
        if state.isTextComposing {
            state.isTextComposing = false
        }
        panel.makeFirstResponder(nil)
        if panel.isKeyWindow {
            panel.resignKey()
        }
        panel.orderFrontRegardless()
        ExternalAppTracker.shared.reactivateLastExternalApp()
    }

    /// Dynamic width of State B (`composing`) scaling cleanly across `308 -> 346 -> 384pt`.
    nonisolated public static func composingWidth(for draftText: String) -> CGFloat {
        let count = draftText.count
        if count > 26 { return Metrics.composingMaxWidth }
        if count > 14 { return Metrics.composingMidWidth }
        return Metrics.composingMinWidth
    }

    nonisolated public static func computeAnchoredFrame(
        anchorTopCenter: CGPoint,
        size: CGSize,
        visibleFrame: CGRect?,
        padX: CGFloat = Metrics.padX,
        padBottom: CGFloat = Metrics.padBottom
    ) -> CGRect {
        var originX = round(anchorTopCenter.x - size.width / 2.0)
        var originY = round(anchorTopCenter.y - size.height)

        if let visible = visibleFrame {
            let minX = visible.minX - padX + 8
            let maxX = visible.maxX - size.width + padX - 8
            if minX <= maxX {
                originX = min(max(originX, minX), maxX)
            }
            let minY = visible.minY - padBottom + 8
            if originY < minY {
                originY = minY
            }
        }

        return CGRect(origin: CGPoint(x: originX, y: originY), size: size)
    }

    private func repositionToActiveScreenIfNeeded(animated: Bool) {
        if hasPositionedOnce && !state.followsDisplays {
            resizePanelToFit(animated: animated)
            return
        }
        let activeScreen = ActiveDisplayResolver.currentActiveScreen()
        let shouldReposition: Bool
        if let activeScreen {
            let descriptor = ActiveDisplayResolver.ScreenDescriptor(
                frame: activeScreen.frame,
                visibleFrame: activeScreen.visibleFrame
            )
            let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
            shouldReposition = ActiveDisplayResolver.shouldRepositionToActiveScreen(
                hasPositionedOnce: hasPositionedOnce,
                isPanelVisible: panel.isVisible,
                currentPanelCenter: center,
                activeScreen: descriptor
            )
        } else {
            shouldReposition = !hasPositionedOnce
        }

        if shouldReposition {
            centerAtTop(on: activeScreen)
        } else {
            resizePanelToFit(animated: animated)
        }
    }

    public func centerAtTop(on screen: NSScreen? = nil) {
        let targetScreen = screen ?? ActiveDisplayResolver.currentActiveScreen()
        let visible = targetScreen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        anchorTopCenter = ActiveDisplayResolver.topCenterAnchor(for: visible)
        let targetSize = Self.panelSize(for: state, isHovering: false)
        let targetFrame = Self.computeAnchoredFrame(
            anchorTopCenter: anchorTopCenter,
            size: targetSize,
            visibleFrame: visible
        )
        applyPanelFrame(targetFrame, animated: false)
        hasPositionedOnce = true
    }

    // MARK: - Private State Bindings & Layout Math

    private func bindState() {
        let pComposing: AnyPublisher<Void, Never> = state.$isTextComposing.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        let pVoice: AnyPublisher<Void, Never> = state.$isVoiceActive.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        let pMuted: AnyPublisher<Void, Never> = state.$isMuted.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        let pPhase: AnyPublisher<Void, Never> = state.$phase.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        let pDraft: AnyPublisher<Void, Never> = state.$composerText
            .map { text -> Int in
                let w = Int(Self.composingWidth(for: text))
                let hasDraft = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return w * 2 + (hasDraft ? 1 : 0)
            }
            .removeDuplicates()
            .map { _ in () }
            .eraseToAnyPublisher()
        let pError: AnyPublisher<Void, Never> = state.$lastError
            .map { !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .removeDuplicates()
            .map { _ in () }
            .eraseToAnyPublisher()
        let pTranscript: AnyPublisher<Void, Never> = state.$liveTranscript
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .removeDuplicates()
            .map { _ in () }
            .eraseToAnyPublisher()

        Publishers.MergeMany([pComposing, pVoice, pMuted, pPhase, pDraft, pError, pTranscript])
            .sink { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.state.isTextComposing && self.hoverCoordinator.isHovering {
                        self.hoverCoordinator.reset()
                    }
                    self.resizePanelToFit(animated: true)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.centerAtTop()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: panel)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handlePanelDidMove()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handlePanelDidMove()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func applyUserDragOrigin(_ origin: CGPoint) {
        isProgrammaticFrameChange = true
        panel.setFrameOrigin(origin)
        isProgrammaticFrameChange = false
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
        syncComposerScreenRect(for: panel.frame, visible: panel.isVisible)
    }

    private func finalizeUserDrag() {
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
        let visible = (panel.screen ?? ActiveDisplayResolver.currentActiveScreen())?.visibleFrame
        let clamped = Self.computeAnchoredFrame(
            anchorTopCenter: anchorTopCenter,
            size: panel.frame.size,
            visibleFrame: visible
        )
        if abs(clamped.origin.x - panel.frame.origin.x) > 0.5 ||
            abs(clamped.origin.y - panel.frame.origin.y) > 0.5 {
            applyPanelFrame(clamped, animated: true)
            anchorTopCenter = NSPoint(x: clamped.midX, y: clamped.maxY)
        } else {
            syncComposerScreenRect(for: panel.frame, visible: panel.isVisible)
        }
    }

    private func handlePanelDidMove() {
        guard hasPositionedOnce else { return }
        guard !isProgrammaticFrameChange && programmaticAnimationCount == 0 else { return }
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
        syncComposerScreenRect(for: panel.frame, visible: panel.isVisible)
    }

    /// Converts an AppKit bottom-left panel frame (which includes transparent shadow margins)
    /// into the visible HUD content rect in CoreGraphics top-left global display coordinates.
    nonisolated public static func visibleContentRectCG(
        panelFrame: CGRect,
        primaryScreenHeight: CGFloat,
        padX: CGFloat = Metrics.padX,
        padTop: CGFloat = Metrics.padTop,
        padBottom: CGFloat = Metrics.padBottom
    ) -> CGRect? {
        let contentW = panelFrame.width - padX * 2
        let contentH = panelFrame.height - padTop - padBottom
        guard contentW > 1, contentH > 1 else { return nil }
        let appKitMinX = panelFrame.minX + padX
        let appKitMaxY = panelFrame.maxY - padTop
        let cgY = primaryScreenHeight - appKitMaxY
        return CGRect(x: appKitMinX, y: cgY, width: contentW, height: contentH)
    }

    private func syncComposerScreenRect(for frame: NSRect, visible: Bool) {
        guard visible else {
            state.composerScreenRectCG = nil
            return
        }
        let primaryHeight = NSScreen.screens.first?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        state.composerScreenRectCG = Self.visibleContentRectCG(
            panelFrame: frame,
            primaryScreenHeight: primaryHeight
        )
    }

    private func handleEscape() {
        let hasDraft = !state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if state.isTextComposing || hasDraft {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
            }
            releaseFocusAndRestoreExternalApp()
        } else if NativeHUDInteraction.isBusyPhase(state.phase) {
            state.onInterrupt?()
        }
    }

    /// Computes exact top-center panel size across all 4 `SkydiveHUDMode` states.
    /// Deliberately invariant to `isHovering` so hovering NEVER resizes or flickers the NSPanel.
    internal static func panelSize(for state: AppState, isHovering: Bool = false) -> CGSize {
        _ = isHovering
        let mode = SkydiveHUDMode.resolve(for: state)
        let contentSize: CGSize

        switch mode {
        case .idleCapsule:
            let hasError = !(state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let width = hasError ? max(Metrics.idleCapsuleWidth, Metrics.auxStripWidth) : Metrics.idleCapsuleWidth
            let height = Metrics.capsuleHeight + (hasError ? (Metrics.auxStripSpacing + Metrics.auxStripHeight) : 0)
            contentSize = CGSize(width: width, height: height)

        case .composing:
            let width = Self.composingWidth(for: state.composerText)
            let miniCloudExtra: CGFloat = state.isVoiceActive
                ? (Metrics.miniCloudDiameter - Metrics.miniCloudTopOverlap)
                : 0
            contentSize = CGSize(width: width, height: Metrics.capsuleHeight + miniCloudExtra)

        case .listeningOrb:
            let hasTranscript = !state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let width = hasTranscript ? max(Metrics.orbMicroContentWidth, Metrics.auxStripWidth) : Metrics.orbMicroContentWidth
            let orbStackHeight = Metrics.orbCoreDiameter + Metrics.statusPillHeight - Metrics.statusPillTopOverlap
            let height = orbStackHeight + (hasTranscript ? (Metrics.auxStripSpacing + Metrics.auxStripHeight) : 0)
            contentSize = CGSize(width: width, height: height)

        case .workingOrb:
            let orbStackHeight = Metrics.orbCoreDiameter + Metrics.statusPillHeight - Metrics.statusPillTopOverlap
            contentSize = CGSize(width: Metrics.orbMicroContentWidth, height: orbStackHeight)
        }

        return CGSize(
            width: contentSize.width + Metrics.padX * 2,
            height: contentSize.height + Metrics.padTop + Metrics.padBottom
        )
    }

    internal func resizePanelToFit(animated: Bool) {
        if !hasPositionedOnce {
            centerAtTop()
            return
        }

        let newSize = Self.panelSize(for: state, isHovering: false)
        let visible = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        let targetFrame = Self.computeAnchoredFrame(
            anchorTopCenter: anchorTopCenter,
            size: newSize,
            visibleFrame: visible
        )

        let current = panel.frame
        if abs(current.origin.x - targetFrame.origin.x) < 0.5 &&
            abs(current.origin.y - targetFrame.origin.y) < 0.5 &&
            abs(current.width - targetFrame.width) < 0.5 &&
            abs(current.height - targetFrame.height) < 0.5 {
            return
        }

        // Expand transparent backing NSPanel immediately so SwiftUI spring transitions never clip.
        let isExpanding = targetFrame.width > current.width + 0.5 || targetFrame.height > current.height + 0.5
        applyPanelFrame(targetFrame, animated: animated && !isExpanding)
    }

    private func applyPanelFrame(_ targetFrame: NSRect, animated: Bool) {
        if animated && panel.isVisible {
            programmaticAnimationCount += 1
            isProgrammaticFrameChange = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.programmaticAnimationCount = max(0, self.programmaticAnimationCount - 1)
                }
            })
            isProgrammaticFrameChange = false
        } else {
            isProgrammaticFrameChange = true
            panel.setFrame(targetFrame, display: true)
            isProgrammaticFrameChange = false
        }
        syncComposerScreenRect(for: targetFrame, visible: panel.isVisible)
    }
}

// MARK: - HUD Presentation & Interaction Helpers

public enum CollapsedOrbStyle {
    /// Floating cloud orb renders purely transparently without a dark circular platter behind it.
    public static let usesDarkPlatter: Bool = false
    public static let orbDimension: CGFloat = ComposerPanelController.Metrics.orbCoreDiameter
    public static let orbCoreDiameter: CGFloat = ComposerPanelController.Metrics.orbCoreDiameter
    public static let closeButtonDimension: CGFloat = ComposerPanelController.Metrics.orbCloseDiameter
    /// Top-left dismiss button stays hidden by default and reveals only on pointer hover.
    public static let showsCloseButtonOnlyOnHover: Bool = true

    public static func shouldShowCloseButton(isOrbHovering: Bool, isCloseHovering: Bool) -> Bool {
        isOrbHovering || isCloseHovering
    }

    @MainActor
    public static func handleCloseTap(state: AppState) {
        state.onDismissOverlay?()
    }
}

public struct VoiceMicButtonPresentation: Equatable, Sendable {
    public let systemName: String
    public let isLit: Bool
    public let isMutedStyle: Bool
    public let helpText: String

    public static func resolve(
        isVoiceActive: Bool,
        isMuted: Bool,
        hotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    ) -> VoiceMicButtonPresentation {
        if !isVoiceActive {
            return VoiceMicButtonPresentation(
                systemName: "mic",
                isLit: false,
                isMutedStyle: false,
                helpText: "开启语音对话 (\(hotkeyLabel))"
            )
        }
        if isMuted {
            return VoiceMicButtonPresentation(
                systemName: "mic.slash.fill",
                isLit: false,
                isMutedStyle: true,
                helpText: "语音已静音 · 点击停止语音 (\(hotkeyLabel))"
            )
        }
        return VoiceMicButtonPresentation(
            systemName: "mic.fill",
            isLit: true,
            isMutedStyle: false,
            helpText: "停止语音对话 (\(hotkeyLabel))"
        )
    }

    @MainActor
    public static func handleVoiceButtonTap(state: AppState) {
        if !state.isVoiceActive && state.isTextComposing {
            state.isTextComposing = false
            state.onReleaseFocus?()
        }
        state.onToggleVoice?()
    }
}

/// Centralized, testable interaction handlers for the 4-state ChatGPT Skydive HUD.
public enum NativeHUDInteraction {
    public static func isBusyPhase(_ phase: AgentPhase) -> Bool {
        phase == .thinking || phase == .working || phase == .responding
    }

    /// Tapping the 68pt cloud orb enters focused `composing` text input (matching original ChatGPT Skydive).
    @MainActor
    public static func handleOrbTap(state: AppState, fallbackFocus: (() -> Void)? = nil) {
        if let focus = state.onFocusText {
            focus()
        } else if let fallbackFocus {
            fallbackFocus()
        } else {
            state.isTextComposing = true
            if state.phase == .idle {
                state.phase = .composing
            }
        }
    }

    /// Tapping the solid circular Stop button interrupts when working/thinking/responding,
    /// or stops voice listening and returns to `idleCapsule` when listening/muted.
    @MainActor
    public static func handleStopButtonTap(state: AppState) {
        if isBusyPhase(state.phase) {
            state.onInterrupt?()
        } else if state.isVoiceActive || state.phase == .listening || state.phase == .muted {
            state.onToggleVoice?()
        }
    }

    /// Submits non-empty text from the inline composer and collapses immediately back to cloud orb or idle capsule.
    @MainActor
    @discardableResult
    public static func submitComposerText(state: AppState) -> Bool {
        let prompt = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return false }
        state.composerText = ""
        state.isTextComposing = false
        if state.phase == .composing {
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        state.onReleaseFocus?()
        state.onSubmitText?(prompt)
        return true
    }

    /// Collapses inline text composing cleanly without interrupting active work.
    @MainActor
    public static func dismissTextComposing(state: AppState, clearDraft: Bool = false) {
        if clearDraft {
            state.composerText = ""
        }
        state.isTextComposing = false
        if state.phase == .composing {
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        state.onReleaseFocus?()
    }
}

// MARK: - SwiftUI 4-State ChatGPT Skydive / MiniSkydive Polymorphic HUD

private struct ComposerRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    @ObservedObject var focusCoordinator: ComposerFocusCoordinator
    @ObservedObject var hoverCoordinator: HUDHoverCoordinator
    let dragBridge: HUDDragBridge
    let onBeginComposing: () -> Void
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat

    @FocusState private var isInputFocused: Bool

    private var mode: SkydiveHUDMode {
        SkydiveHUDMode.resolve(for: state)
    }

    private var trimmedDraft: String {
        state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isBusy: Bool {
        NativeHUDInteraction.isBusyPhase(state.phase)
    }

    private var trimmedTranscript: String {
        state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedError: String {
        (state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)

        VStack(alignment: .center, spacing: ComposerPanelController.Metrics.auxStripSpacing) {
            primaryHUD(palette: palette)

            if mode == .idleCapsule, !trimmedError.isEmpty {
                errorMicroPill(trimmedError, palette: palette)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if mode == .listeningOrb, !trimmedTranscript.isEmpty {
                transcriptMicroPill(trimmedTranscript, palette: palette)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, padX)
        .padding(.top, padTop)
        .padding(.bottom, padBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contextMenu {
            Button(state.isVoiceActive ? "停止语音 (\(state.voiceHotkeyLabel))" : "开启语音 (\(state.voiceHotkeyLabel))") {
                state.onToggleVoice?()
            }
            Button("键入指令 (⌥K)") {
                onBeginComposing()
            }
            if isBusy {
                Button("中断当前任务 (Esc)") {
                    state.onInterrupt?()
                }
            }
            Divider()
            if !state.drawnShapes.isEmpty || !state.highlights.isEmpty || !state.floatingLabels.isEmpty {
                Button("清除屏幕标注") {
                    state.clearHighlights()
                    state.clearShapes()
                }
            }
            Button("历史记录…") {
                state.onOpenNotes?()
            }
            Button("系统权限检查…") {
                state.onOpenPermissions?()
            }
            Divider()
            Button("隐藏悬浮条") {
                CollapsedOrbStyle.handleCloseTap(state: state)
            }
            Button("退出 Copilot Skydive") {
                if let onQuit = state.onQuit {
                    onQuit()
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: mode)
        .animation(.easeOut(duration: 0.16), value: trimmedError.isEmpty)
        .animation(.easeOut(duration: 0.16), value: trimmedTranscript.isEmpty)
        .onChange(of: focusCoordinator.focusTick) { _, _ in
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: state.isTextComposing) { _, composing in
            if composing {
                hoverCoordinator.reset()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    isInputFocused = true
                }
            } else {
                isInputFocused = false
            }
        }
        .onChange(of: isInputFocused) { wasFocused, nowFocused in
            if wasFocused && !nowFocused && state.isTextComposing && trimmedDraft.isEmpty {
                NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: false)
            }
        }
    }

    // MARK: - Primary 4-State Polymorphic Surface

    @ViewBuilder
    private func primaryHUD(palette: GlassPalette) -> some View {
        switch mode {
        case .idleCapsule:
            idleCapsuleView(palette: palette)
                .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))
        case .composing:
            composingCapsuleView(palette: palette)
                .transition(.scale(scale: 0.96, anchor: .top).combined(with: .opacity))
        case .listeningOrb:
            activeCloudOrbView(isWorking: false, palette: palette)
                .transition(.scale(scale: 0.86, anchor: .top).combined(with: .opacity))
        case .workingOrb:
            activeCloudOrbView(isWorking: true, palette: palette)
                .transition(.scale(scale: 0.90, anchor: .top).combined(with: .opacity))
        }
    }

    // MARK: - State A: Idle Compact Capsule (`Control computer` + mic)

    private func idleCapsuleView(palette: GlassPalette) -> some View {
        let showClose = hoverCoordinator.isHovering

        return ZStack(alignment: .topLeading) {
            HStack(spacing: 8) {
                HUDDraggableTapArea(
                    dragBridge: dragBridge,
                    onDragStarted: { hoverCoordinator.reset() },
                    onTap: { onBeginComposing() }
                ) {
                    Text("Control computer")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.placeholderText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: ComposerPanelController.Metrics.capsuleHeight)
                        .contentShape(Rectangle())
                }

                Button {
                    VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
                } label: {
                    Image(systemName: "mic")
                        .font(.system(size: 14.5, weight: .regular))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(showClose ? palette.controlFill : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("开启语音聆听 (\(state.voiceHotkeyLabel))")
            }
            .padding(.leading, 18)
            .padding(.trailing, 8)
            .frame(
                width: ComposerPanelController.Metrics.idleCapsuleWidth,
                height: ComposerPanelController.Metrics.capsuleHeight
            )
            .skydiveLiquidGlass(cornerRadius: 22, interactive: true)
            .onHover { hoverCoordinator.setZone("surface", hovering: $0) }

            SkydiveCornerCloseButton(
                diameter: ComposerPanelController.Metrics.capsuleCloseDiameter,
                helpText: "隐藏悬浮条",
                onHoverChanged: { hoverCoordinator.setSecondaryZone("close", hovering: $0) }
            ) {
                hoverCoordinator.reset()
                CollapsedOrbStyle.handleCloseTap(state: state)
            }
            .offset(x: -6, y: -6)
            .opacity(showClose ? 1 : 0)
            .scaleEffect(showClose ? 1.0 : 0.82)
            .allowsHitTesting(showClose)
            .animation(.easeOut(duration: 0.14), value: showClose)
        }
    }

    // MARK: - State B: Focused Inline Text Composing Capsule (`308–384 x 44pt` + 2.1pt Blue Focus Ring)

    private func composingCapsuleView(palette: GlassPalette) -> some View {
        let placeholder = state.isVoiceActive ? "Talk or type" : "Control computer"
        let width = ComposerPanelController.composingWidth(for: state.composerText)

        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                HStack(spacing: 8) {
                    TextField(placeholder, text: $state.composerText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.primaryText)
                        .focused($isInputFocused)
                        .onSubmit {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                _ = NativeHUDInteraction.submitComposerText(state: state)
                            }
                        }

                    if !trimmedDraft.isEmpty {
                        Button {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                _ = NativeHUDInteraction.submitComposerText(state: state)
                            }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(palette.accentBlue))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("发送 (Enter)")
                    } else if state.isVoiceActive || isBusy {
                        HStack(spacing: 8) {
                            SkydiveAudioDotsView(
                                audioLevel: state.audioRMS,
                                active: state.isVoiceActive && !state.isMuted
                            )
                            SkydiveStopCircleButton(
                                diameter: 26,
                                helpText: isBusy ? "中断任务 (Esc)" : "停止聆听 (\(state.voiceHotkeyLabel))"
                            ) {
                                NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: false)
                                NativeHUDInteraction.handleStopButtonTap(state: state)
                            }
                        }
                    } else {
                        Button {
                            VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
                        } label: {
                            Image(systemName: "mic")
                                .font(.system(size: 14.5, weight: .regular))
                                .foregroundStyle(palette.iconPrimary)
                                .frame(width: 30, height: 30)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("开启语音聆听 (\(state.voiceHotkeyLabel))")
                    }
                }
                .padding(.leading, 18)
                .padding(.trailing, 9)
                .frame(width: width, height: ComposerPanelController.Metrics.capsuleHeight)
                .skydiveLiquidGlass(cornerRadius: 22, interactive: true, focusRing: true)

                SkydiveCornerCloseButton(
                    diameter: ComposerPanelController.Metrics.capsuleCloseDiameter,
                    helpText: (state.isVoiceActive || isBusy || !trimmedDraft.isEmpty) ? "收起输入 (Esc)" : "关闭 (Esc)"
                ) {
                    if !trimmedDraft.isEmpty || state.isVoiceActive || isBusy {
                        NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
                    } else {
                        NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
                        CollapsedOrbStyle.handleCloseTap(state: state)
                    }
                }
                .offset(x: -6, y: -6)
            }

            if state.isVoiceActive {
                Button {
                    NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: false)
                } label: {
                    SkydiveCloudOrbView(
                        isWorking: isBusy,
                        isMuted: state.isMuted,
                        isSpeaking: state.phase == .responding,
                        audioLevel: state.audioRMS,
                        size: ComposerPanelController.Metrics.miniCloudDiameter,
                        miniMode: true
                    )
                }
                .buttonStyle(.plain)
                .padding(.top, -ComposerPanelController.Metrics.miniCloudTopOverlap)
                .help("折回悬浮云球")
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.84), value: width)
    }

    // MARK: - State C & D: 68pt 6-Lobe Translucent Cloud Orb + Overlapping 29pt Status & Stop Micro-Pill

    private func activeCloudOrbView(isWorking: Bool, palette: GlassPalette) -> some View {
        let showClose = hoverCoordinator.isHovering
        let pillLabel = SkydiveHUDMode.statusPillText(
            phase: state.phase,
            isMuted: state.isMuted,
            statusText: state.statusText
        )

        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                HUDDraggableTapArea(
                    dragBridge: dragBridge,
                    onDragStarted: { hoverCoordinator.reset() },
                    onTap: { onBeginComposing() }
                ) {
                    SkydiveCloudOrbView(
                        isWorking: isWorking,
                        isMuted: state.isMuted,
                        isSpeaking: state.phase == .responding,
                        audioLevel: state.audioRMS,
                        size: ComposerPanelController.Metrics.orbCoreDiameter,
                        miniMode: false
                    )
                    .contentShape(Circle())
                }
                .help("点击输入文字 · 拖拽移动 · 右键打开菜单")
                .onHover { hoverCoordinator.setZone("surface", hovering: $0) }

                SkydiveCornerCloseButton(
                    diameter: ComposerPanelController.Metrics.orbCloseDiameter,
                    helpText: "隐藏悬浮云球",
                    onHoverChanged: { hoverCoordinator.setSecondaryZone("close", hovering: $0) }
                ) {
                    hoverCoordinator.reset()
                    CollapsedOrbStyle.handleCloseTap(state: state)
                }
                .offset(x: -2, y: 0)
                .opacity(showClose ? 1 : 0)
                .scaleEffect(showClose ? 1.0 : 0.82)
                .allowsHitTesting(showClose)
                .animation(.easeOut(duration: 0.14), value: showClose)
            }

            // Signature ChatGPT Skydive overlapping 29pt liquid glass micro-pill + 20pt solid Stop button
            HStack(spacing: 8) {
                Text(pillLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                SkydiveStopCircleButton(
                    diameter: 20,
                    helpText: isWorking ? "中断当前任务 (Esc)" : "停止语音聆听 (\(state.voiceHotkeyLabel))"
                ) {
                    NativeHUDInteraction.handleStopButtonTap(state: state)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 5)
            .frame(height: ComposerPanelController.Metrics.statusPillHeight)
            .skydiveLiquidGlass(cornerRadius: 14.5, interactive: true)
            .padding(.top, -ComposerPanelController.Metrics.statusPillTopOverlap)
            .onHover { hoverCoordinator.setZone("pill", hovering: $0) }
        }
    }

    // MARK: - Auxiliary Micro-Pills (Live Transcript & Error Notice)

    private func transcriptMicroPill(_ text: String, palette: GlassPalette) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(palette.secondaryText)
            .lineLimit(1)
            .truncationMode(.head)
            .padding(.horizontal, 12)
            .frame(maxWidth: ComposerPanelController.Metrics.auxStripWidth - 8, minHeight: ComposerPanelController.Metrics.auxStripHeight)
            .skydiveLiquidGlass(cornerRadius: 14, clearStyle: true, interactive: false)
    }

    private func errorMicroPill(_ message: String, palette: GlassPalette) -> some View {
        Button {
            state.lastError = nil
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accentCoral)
                Text(message)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: ComposerPanelController.Metrics.auxStripWidth - 8, minHeight: ComposerPanelController.Metrics.auxStripHeight)
            .skydiveLiquidGlass(cornerRadius: 14, tint: NSColor.systemRed.withAlphaComponent(0.10), interactive: true)
        }
        .buttonStyle(.plain)
        .help("点击关闭提示")
    }
}

/// Unified tap-vs-drag wrapper: clicks (<4pt travel) enter text composing while drags smoothly reposition the floating panel.
private struct HUDDraggableTapArea<Content: View>: View {
    let dragBridge: HUDDragBridge
    let onDragStarted: () -> Void
    let onTap: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var dragStartMouse: CGPoint? = nil
    @State private var dragStartOrigin: CGPoint? = nil
    @State private var didExceedDragThreshold = false

    var body: some View {
        content()
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        let screenMouse = NSEvent.mouseLocation
                        if dragStartMouse == nil {
                            dragStartMouse = screenMouse
                            dragStartOrigin = dragBridge.originProvider?()
                            didExceedDragThreshold = false
                        }
                        guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
                        let dx = screenMouse.x - startMouse.x
                        let dy = screenMouse.y - startMouse.y
                        if !didExceedDragThreshold && hypot(dx, dy) >= 4.0 {
                            didExceedDragThreshold = true
                            onDragStarted()
                        }
                        if didExceedDragThreshold {
                            dragBridge.onDragOrigin?(CGPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
                        }
                    }
                    .onEnded { _ in
                        let wasDrag = didExceedDragThreshold
                        dragStartMouse = nil
                        dragStartOrigin = nil
                        didExceedDragThreshold = false
                        if wasDrag {
                            dragBridge.onDragEnd?()
                        } else {
                            onTap()
                        }
                    }
            )
    }
}
