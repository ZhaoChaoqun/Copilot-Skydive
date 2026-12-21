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

/// Coordinates multi-zone hover across the floating orb and its subtle side micro-controls
/// with a brief exit grace window so moving the pointer from the orb to a button never flickers.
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

    /// Secondary hover zones (close '×' and side micro-controls) keep hover active once the pointer
    /// has entered via the orb, without allowing invisible side wings to wake hover at rest.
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

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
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

    /// Resolves the live `NSScreen` containing `NSEvent.mouseLocation`,
    /// falling back to `NSScreen.main ?? NSScreen.screens.first`.
    @MainActor
    public static func currentActiveScreen(
        mouseLocation: CGPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens,
        mainScreen: NSScreen? = NSScreen.main
    ) -> NSScreen? {
        guard !screens.isEmpty else { return mainScreen }
        let descriptors = screens.map { ScreenDescriptor(frame: $0.frame, visibleFrame: $0.visibleFrame) }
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

/// Bridges orb drag gestures from SwiftUI into `ComposerPanelController` without retain cycles.
@MainActor
private final class HUDDragBridge {
    var originProvider: (() -> CGPoint)?
    var onDragOrigin: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
}

/// Controls the minimal native-style top floating HUD:
/// centered 46pt Liquid Glass orb + compact micro status pill underneath + restrained hover controls + inline `⌥K` text composer.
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

    // Padding keeps Liquid Glass ambient shadows & active orb glow completely unclipped while transparent pixels click through.
    public enum Metrics {
        public static let padX: CGFloat = 24
        public static let padTop: CGFloat = 14
        public static let padBottom: CGFloat = 24
        public static let topMenuBarGap: CGFloat = 12

        public static let orbCoreDiameter: CGFloat = 46
        public static let orbContentSize = CGSize(width: 60, height: 52)
        public static let hoverControlButtonSize: CGFloat = 24
        public static let hoverControlSpacing: CGFloat = 8
        public static let hoverContentWidth: CGFloat = 136

        public static let statusPillTopSpacing: CGFloat = 2
        public static let statusPillHeight: CGFloat = 24
        public static let statusPillCompactWidth: CGFloat = 148
        public static let statusPillExpandedWidth: CGFloat = 228

        public static let composingWidth: CGFloat = 360
        public static let composingHeight: CGFloat = 52
    }

    internal var panelFrame: NSRect { panel.frame }
    internal var currentAnchorTopCenter: NSPoint { anchorTopCenter }
    internal var hostingViewSizingOptions: NSHostingSizingOptions { hostingView.sizingOptions }
    internal var panelAppearanceName: NSAppearance.Name? { panel.appearance?.name }
    internal var panelAcceptsMouseMovedEvents: Bool { panel.acceptsMouseMovedEvents }
    internal var isHoveringControls: Bool { hoverCoordinator.isHovering }

    internal func setHoveringForTesting(_ hovering: Bool) {
        hoverCoordinator.setHoveringImmediately(hovering)
        resizePanelToFit(animated: false)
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

        let rootView = ComposerRootView(
            state: state,
            focusCoordinator: focusCoordinator,
            hoverCoordinator: hoverCoordinator,
            dragBridge: dragBridge,
            padX: Metrics.padX,
            padTop: Metrics.padTop,
            padBottom: Metrics.padBottom
        )
        let hostingView = NSHostingView(rootView: rootView)
        // Prevent AppKit Auto Layout from growing the NSPanel rightwards (keeping origin.x fixed)
        // when SwiftUI swaps between Orb / Micro Status Pill / Inline Composing sizes.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: initialSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.panel = panel
        self.hostingView = hostingView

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
    }

    public var isPanelVisible: Bool { panel.isVisible }

    public func hide() {
        hoverCoordinator.reset()
        if state.isTextComposing {
            releaseFocusAndRestoreExternalApp()
        }
        panel.orderOut(nil)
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
    }

    /// Drops Composer key focus cleanly while keeping the floating HUD visible, and reactivates
    /// the previously active external application so subsequent screenshots and AX queries target it.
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
        // Align visual orb top (inside padTop) cleanly below the menu bar and anchor top-center.
        anchorTopCenter = ActiveDisplayResolver.topCenterAnchor(for: visible)
        let targetSize = Self.panelSize(for: state, isHovering: hoverCoordinator.isHovering)
        let targetFrame = Self.computeAnchoredFrame(
            anchorTopCenter: anchorTopCenter,
            size: targetSize,
            visibleFrame: visible
        )
        applyPanelFrame(targetFrame, animated: false)
        hasPositionedOnce = true
    }

    // MARK: - Private

    private func bindState() {
        Publishers.MergeMany(
            state.$isExpanded.map { _ in () }.eraseToAnyPublisher(),
            state.$isTextComposing.map { _ in () }.eraseToAnyPublisher(),
            state.$phase.map { _ in () }.eraseToAnyPublisher(),
            state.$lastError.map { _ in () }.eraseToAnyPublisher(),
            state.$liveTranscript
                .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .removeDuplicates()
                .map { _ in () }
                .eraseToAnyPublisher()
        )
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
        }
    }

    private func handlePanelDidMove() {
        guard hasPositionedOnce else { return }
        guard !isProgrammaticFrameChange && programmaticAnimationCount == 0 else { return }
        // Only record a new anchor when the user is actively dragging the panel with the mouse.
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
    }

    private func handleEscape() {
        if state.isTextComposing {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                NativeHUDInteraction.dismissTextComposing(state: state)
            }
            releaseFocusAndRestoreExternalApp()
        } else if state.phase == .working || state.phase == .thinking || state.phase == .responding {
            state.onInterrupt?()
        }
    }

    internal static func panelSize(for state: AppState, isHovering: Bool = false) -> CGSize {
        _ = isHovering
        let statusPill = NativeHUDStatusPillPresentation.resolve(for: state)
        let pillExtraHeight: CGFloat = statusPill != nil
            ? (Metrics.statusPillTopSpacing + Metrics.statusPillHeight)
            : 0

        let contentSize: CGSize
        if state.isTextComposing {
            contentSize = CGSize(
                width: Metrics.composingWidth,
                height: Metrics.composingHeight + pillExtraHeight
            )
        } else {
            // Keep NSPanel width >= hoverContentWidth at all times (transparent wings click through)
            // so hovering over the orb NEVER resizes/moves the panel or resets NSTrackingAreas.
            var width = max(Metrics.orbContentSize.width, Metrics.hoverContentWidth)
            if let statusPill {
                let pillWidth = statusPill.requiresExpandedWidth
                    ? Metrics.statusPillExpandedWidth
                    : Metrics.statusPillCompactWidth
                width = max(width, pillWidth)
            }
            contentSize = CGSize(
                width: width,
                height: Metrics.orbContentSize.height + pillExtraHeight
            )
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

        let newSize = Self.panelSize(for: state, isHovering: hoverCoordinator.isHovering)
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

        // Expand the transparent backing NSPanel immediately so SwiftUI's spring transitions are never clipped.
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
    }
}

// MARK: - Minimal Native HUD Presentation & Interaction Models

public enum CollapsedOrbStyle {
    /// Floating orb renders purely transparently without a heavy dark platter behind it.
    public static let usesDarkPlatter: Bool = false
    /// Outer safe dimension including active halo room (`orbCoreDiameter` is 46pt).
    public static let orbDimension: CGFloat = 60
    public static let orbCoreDiameter: CGFloat = ComposerPanelController.Metrics.orbCoreDiameter
    public static let closeButtonDimension: CGFloat = 18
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

/// Pure, testable presentation model for the compact micro status pill positioned directly below the floating orb.
public struct NativeHUDStatusPillPresentation: Equatable, Sendable {
    public enum IndicatorStyle: Equatable, Sendable {
        case audioReactive
        case pulsing
        case muted
        case error
    }

    public enum TapAction: Equatable, Sendable {
        case stopVoice
        case interrupt
        case dismissError
    }

    public let label: String
    public let indicatorStyle: IndicatorStyle
    public let isLiveTranscript: Bool
    public let tapAction: TapAction
    public let maxDisplayWidth: CGFloat

    public var requiresExpandedWidth: Bool {
        isLiveTranscript || indicatorStyle == .error
    }

    public static func resolve(
        phase: AgentPhase,
        liveTranscript: String,
        lastError: String?,
        isTextComposing: Bool
    ) -> NativeHUDStatusPillPresentation? {
        let trimmedTranscript = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedError = (lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch phase {
        case .listening:
            if !trimmedTranscript.isEmpty && !isTextComposing {
                return NativeHUDStatusPillPresentation(
                    label: trimmedTranscript,
                    indicatorStyle: .audioReactive,
                    isLiveTranscript: true,
                    tapAction: .stopVoice,
                    maxDisplayWidth: 214
                )
            }
            return NativeHUDStatusPillPresentation(
                label: "Listening",
                indicatorStyle: .audioReactive,
                isLiveTranscript: false,
                tapAction: .stopVoice,
                maxDisplayWidth: 136
            )

        case .thinking:
            return NativeHUDStatusPillPresentation(
                label: "Thinking",
                indicatorStyle: .pulsing,
                isLiveTranscript: false,
                tapAction: .interrupt,
                maxDisplayWidth: 136
            )

        case .working:
            return NativeHUDStatusPillPresentation(
                label: "Working",
                indicatorStyle: .pulsing,
                isLiveTranscript: false,
                tapAction: .interrupt,
                maxDisplayWidth: 136
            )

        case .responding:
            return NativeHUDStatusPillPresentation(
                label: "Responding",
                indicatorStyle: .pulsing,
                isLiveTranscript: false,
                tapAction: .interrupt,
                maxDisplayWidth: 142
            )

        case .muted:
            return NativeHUDStatusPillPresentation(
                label: "Muted",
                indicatorStyle: .muted,
                isLiveTranscript: false,
                tapAction: .stopVoice,
                maxDisplayWidth: 120
            )

        case .idle, .composing:
            if !isTextComposing && !trimmedError.isEmpty {
                return NativeHUDStatusPillPresentation(
                    label: trimmedError,
                    indicatorStyle: .error,
                    isLiveTranscript: false,
                    tapAction: .dismissError,
                    maxDisplayWidth: 214
                )
            }
            return nil
        }
    }

    @MainActor
    public static func resolve(for state: AppState) -> NativeHUDStatusPillPresentation? {
        resolve(
            phase: state.phase,
            liveTranscript: state.liveTranscript,
            lastError: state.lastError,
            isTextComposing: state.isTextComposing
        )
    }
}

/// Pure, testable visibility & icon model for restrained pointer-hover micro-controls around the floating orb.
public struct NativeHUDHoverPresentation: Equatable, Sendable {
    public let showsMicroControls: Bool
    public let primaryActionSystemName: String
    public let primaryActionIsInterrupt: Bool
    public let primaryActionIsLit: Bool
    public let primaryActionIsMuted: Bool
    public let primaryActionHelpText: String

    public static func resolve(
        isPointerHovering: Bool,
        isTextComposing: Bool,
        phase: AgentPhase,
        isVoiceActive: Bool,
        isMuted: Bool,
        hotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    ) -> NativeHUDHoverPresentation {
        let showsControls = isPointerHovering && !isTextComposing
        let isBusy = (phase == .thinking || phase == .working || phase == .responding)

        if isBusy {
            return NativeHUDHoverPresentation(
                showsMicroControls: showsControls,
                primaryActionSystemName: "stop.fill",
                primaryActionIsInterrupt: true,
                primaryActionIsLit: true,
                primaryActionIsMuted: false,
                primaryActionHelpText: "中断当前操作 (Esc)"
            )
        }

        let mic = VoiceMicButtonPresentation.resolve(
            isVoiceActive: isVoiceActive,
            isMuted: isMuted,
            hotkeyLabel: hotkeyLabel
        )
        return NativeHUDHoverPresentation(
            showsMicroControls: showsControls,
            primaryActionSystemName: mic.systemName,
            primaryActionIsInterrupt: false,
            primaryActionIsLit: mic.isLit,
            primaryActionIsMuted: mic.isMutedStyle,
            primaryActionHelpText: mic.helpText
        )
    }
}

/// Centralized, testable interaction handlers for the minimal native top HUD.
public enum NativeHUDInteraction {
    public static func isBusyPhase(_ phase: AgentPhase) -> Bool {
        phase == .thinking || phase == .working || phase == .responding
    }

    /// Tapping the floating orb toggles voice listening when idle/listening/muted,
    /// or interrupts immediately when the agent is thinking/working/responding.
    @MainActor
    public static func handleOrbTap(state: AppState) {
        if isBusyPhase(state.phase) {
            state.onInterrupt?()
        } else {
            VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
        }
    }

    @MainActor
    public static func handleStatusPillTap(
        presentation: NativeHUDStatusPillPresentation,
        state: AppState
    ) {
        switch presentation.tapAction {
        case .stopVoice:
            state.onToggleVoice?()
        case .interrupt:
            state.onInterrupt?()
        case .dismissError:
            state.lastError = nil
        }
    }

    /// Submits non-empty text from the inline composer and collapses immediately back to the minimal orb + micro pill.
    @MainActor
    @discardableResult
    public static func submitComposerText(state: AppState) -> Bool {
        let prompt = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return false }
        state.triggerSubmittedInk()
        state.composerText = ""
        state.isTextComposing = false
        if state.phase == .composing {
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        state.onReleaseFocus?()
        state.onSubmitText?(prompt)
        return true
    }

    /// Collapses the inline text composer back to the minimal floating orb without interrupting background work.
    @MainActor
    public static func dismissTextComposing(state: AppState) {
        state.isTextComposing = false
        if state.phase == .composing {
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        state.onReleaseFocus?()
    }
}

// MARK: - SwiftUI Minimal Native HUD Surface

private struct ComposerRootView: View {
    @ObservedObject var state: AppState
    @ObservedObject var focusCoordinator: ComposerFocusCoordinator
    @ObservedObject var hoverCoordinator: HUDHoverCoordinator
    let dragBridge: HUDDragBridge
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat

    @FocusState private var isInputFocused: Bool

    var body: some View {
        let statusPill = NativeHUDStatusPillPresentation.resolve(for: state)

        VStack(spacing: ComposerPanelController.Metrics.statusPillTopSpacing) {
            if state.isTextComposing {
                NativeHUDTextComposerBar(
                    state: state,
                    isInputFocused: $isInputFocused
                )
                .transition(.scale(scale: 0.86, anchor: .center).combined(with: .opacity))
            } else {
                NativeFloatingOrbRow(
                    state: state,
                    hoverCoordinator: hoverCoordinator,
                    dragBridge: dragBridge
                )
                .transition(.scale(scale: 0.86, anchor: .center).combined(with: .opacity))
            }

            if let statusPill {
                NativeHUDStatusPillView(
                    state: state,
                    presentation: statusPill
                )
                .transition(.scale(scale: 0.88, anchor: .top).combined(with: .opacity))
            }
        }
        .padding(.leading, padX)
        .padding(.trailing, padX)
        .padding(.top, padTop)
        .padding(.bottom, padBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: state.isTextComposing)
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: statusPill)
        .animation(.easeInOut(duration: 0.20), value: state.phase)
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

    @MainActor
    public static func handleKeyboardButtonTap(state: AppState) {
        if state.isTextComposing {
            state.isTextComposing = false
            if state.phase == .composing {
                state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
            }
            state.onReleaseFocus?()
        } else if let focus = state.onFocusText {
            focus()
        } else {
            state.isTextComposing = true
            if state.phase == .idle {
                state.phase = .composing
            }
        }
    }
}

// MARK: - Minimal Floating Orb Row (Centered 46pt Liquid Glass Orb + Hover-Only Micro-Controls)

private struct NativeFloatingOrbRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    @ObservedObject var hoverCoordinator: HUDHoverCoordinator
    let dragBridge: HUDDragBridge

    @State private var isCloseHovering = false

    private var orbDiameter: CGFloat {
        ComposerPanelController.Metrics.orbCoreDiameter
    }

    private var sideOffset: CGFloat {
        orbDiameter * 0.5
            + ComposerPanelController.Metrics.hoverControlSpacing
            + ComposerPanelController.Metrics.hoverControlButtonSize * 0.5
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let hoverUI = NativeHUDHoverPresentation.resolve(
            isPointerHovering: hoverCoordinator.isHovering,
            isTextComposing: state.isTextComposing,
            phase: state.phase,
            isVoiceActive: state.isVoiceActive,
            isMuted: state.isMuted,
            hotkeyLabel: state.voiceHotkeyLabel
        )
        let primaryTint: Color? = hoverUI.primaryActionIsInterrupt
            ? palette.accentCoral
            : (hoverUI.primaryActionIsLit ? palette.accentCyan : (hoverUI.primaryActionIsMuted ? palette.accentAmber : nil))
        let showControls = hoverUI.showsMicroControls

        ZStack {
            // Centered 46pt Liquid Glass Floating Orb — strictly locked to horizontal center (midX)
            NativeFloatingOrbView(
                state: state,
                isHovered: showControls,
                dragBridge: dragBridge,
                onOrbHoverChange: { hovering in
                    hoverCoordinator.setZone("orb", hovering: hovering)
                },
                onDragStarted: {
                    hoverCoordinator.reset()
                }
            )

            // Top-left 18pt dismiss '×' micro-button — permanently mounted with stable geometry (zero tracking-area thrash)
            Button {
                hoverCoordinator.reset()
                CollapsedOrbStyle.handleCloseTap(state: state)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(isCloseHovering ? palette.primaryText : palette.iconPrimary)
                    .frame(
                        width: CollapsedOrbStyle.closeButtonDimension,
                        height: CollapsedOrbStyle.closeButtonDimension
                    )
                    .background(
                        Circle()
                            .fill(
                                palette.isDark
                                    ? Color(white: 0.18, opacity: isCloseHovering ? 0.92 : 0.72)
                                    : Color.white.opacity(isCloseHovering ? 0.96 : 0.86)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.controlBorder, lineWidth: 0.75)
                            )
                            .shadow(color: palette.contactShadowColor, radius: 3, y: 1)
                    )
            }
            .buttonStyle(.plain)
            .contentShape(Circle())
            .offset(x: -17, y: -17)
            .scaleEffect(showControls ? (isCloseHovering ? 1.08 : 1.0) : 0.76)
            .opacity(showControls ? 1 : 0)
            .allowsHitTesting(showControls)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isCloseHovering = showControls && hovering
                }
                hoverCoordinator.setSecondaryZone("close", hovering: hovering)
            }
            .help("隐藏悬浮球")

            // Left micro-control: Voice toggle or Interrupt when busy
            HoverMicroCircleButton(
                systemName: hoverUI.primaryActionSystemName,
                tint: primaryTint,
                isProminentTint: hoverUI.primaryActionIsLit,
                helpText: hoverUI.primaryActionHelpText,
                onHoverChanged: { hovering in
                    hoverCoordinator.setSecondaryZone("left", hovering: hovering)
                }
            ) {
                if hoverUI.primaryActionIsInterrupt {
                    state.onInterrupt?()
                } else {
                    VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
                }
            }
            .offset(x: -sideOffset, y: 0)
            .scaleEffect(showControls ? 1.0 : 0.76)
            .opacity(showControls ? 1 : 0)
            .allowsHitTesting(showControls)

            // Right micro-control: Inline text composer (⌥K)
            HoverMicroCircleButton(
                systemName: "keyboard",
                tint: nil,
                isProminentTint: false,
                helpText: "键入文字指令 (⌥K)",
                onHoverChanged: { hovering in
                    hoverCoordinator.setSecondaryZone("right", hovering: hovering)
                }
            ) {
                hoverCoordinator.reset()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    VoiceMicButtonPresentation.handleKeyboardButtonTap(state: state)
                }
            }
            .offset(x: sideOffset, y: 0)
            .scaleEffect(showControls ? 1.0 : 0.76)
            .opacity(showControls ? 1 : 0)
            .allowsHitTesting(showControls)
        }
        .frame(
            width: ComposerPanelController.Metrics.hoverContentWidth,
            height: ComposerPanelController.Metrics.orbContentSize.height
        )
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: showControls)
        .onDisappear {
            isCloseHovering = false
        }
    }
}

// MARK: - 46pt Liquid Glass Floating Orb with BrandMarkView & Phase-Reactive Aura

private struct NativeFloatingOrbView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let isHovered: Bool
    let dragBridge: HUDDragBridge
    let onOrbHoverChange: (Bool) -> Void
    let onDragStarted: () -> Void

    @State private var isPressed = false
    @State private var dragStartMouse: CGPoint? = nil
    @State private var dragStartOrigin: CGPoint? = nil
    @State private var didExceedDragThreshold = false

    private let diameter: CGFloat = ComposerPanelController.Metrics.orbCoreDiameter

    private var clampedAudio: CGFloat {
        CGFloat(min(max(state.audioRMS, 0), 1.0))
    }

    private var isWorkingFlow: Bool {
        state.phase == .thinking || state.phase == .working
    }

    private var isActivePhase: Bool {
        switch state.phase {
        case .listening, .thinking, .working, .responding:
            return true
        case .idle, .composing, .muted:
            return false
        }
    }

    private var phaseGlassTint: NSColor? {
        switch state.phase {
        case .listening:
            return NSColor(calibratedRed: 0.24, green: 0.76, blue: 1.0, alpha: 0.24)
        case .thinking, .working:
            return NSColor(calibratedRed: 0.16, green: 0.56, blue: 1.0, alpha: 0.30)
        case .responding:
            return NSColor(calibratedRed: 0.18, green: 0.78, blue: 0.90, alpha: 0.20)
        case .muted:
            return NSColor.systemOrange.withAlphaComponent(0.16)
        case .idle, .composing:
            return nil
        }
    }

    private func primaryGlowColor(for palette: GlassPalette) -> Color {
        switch state.phase {
        case .listening:
            return Color(red: 0.20, green: 0.78, blue: 1.00)
        case .thinking, .working:
            return Color(red: 0.18, green: 0.54, blue: 1.00)
        case .responding:
            return palette.accentCyan
        case .muted:
            return palette.accentAmber
        case .idle, .composing:
            return palette.accentBlue
        }
    }

    private var orbHelpText: String {
        if NativeHUDInteraction.isBusyPhase(state.phase) {
            return "点击中断当前操作 (Esc) · 拖动可移动位置"
        }
        return state.isVoiceActive
            ? "点击停止语音 (\(state.voiceHotkeyLabel)) · 拖动可移动位置"
            : "点击开启语音 (\(state.voiceHotkeyLabel)) · 拖动可移动位置"
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let glowColor = primaryGlowColor(for: palette)
        let audioScale: CGFloat = state.phase == .listening ? (1.0 + clampedAudio * 0.055) : 1.0
        let hoverScale: CGFloat = isPressed ? 0.94 : (isHovered ? 1.04 : 1.0)

        ZStack {
            // Core 46pt Liquid Glass Sphere containing Copilot Skydive's BrandMarkView
            ZStack {
                LiquidGlassBackground(
                    cornerRadius: diameter * 0.5,
                    tintColor: phaseGlassTint,
                    clearStyle: false,
                    interactive: true
                )

                // Copilot Skydive scalloped glass cloud + cursor mark seamlessly nestled inside the sphere
                BrandMarkView(
                    phase: state.phase,
                    audioLevel: state.audioRMS,
                    size: diameter,
                    showPhaseRing: false
                )
                .scaleEffect(1.08)

                // Phase-reactive luminous atmospheric veil inside the sphere
                orbInteriorAtmosphere(palette: palette, glowColor: glowColor)

                // Crisp top-leading glass specular reflection arc
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(palette.isDark ? 0.28 : 0.48),
                                Color.white.opacity(0.06),
                                Color.clear
                            ],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .padding(1.5)
            }
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                isActivePhase ? glowColor.opacity(0.85) : palette.rimTopLeading,
                                isActivePhase ? Color.white.opacity(0.75) : palette.rimMid,
                                isActivePhase ? glowColor.opacity(0.45) : palette.rimBottomTrailing
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: isActivePhase ? 1.25 : 0.95
                    )
            )
            .background(
                orbOuterAura(palette: palette, glowColor: glowColor)
                    .allowsHitTesting(false)
            )
            .shadow(
                color: isActivePhase
                    ? glowColor.opacity(palette.isDark ? 0.48 : 0.36)
                    : palette.contactShadowColor,
                radius: isActivePhase ? (8 + clampedAudio * 5) : 5,
                x: 0,
                y: isActivePhase ? 2 : 2.5
            )
            .shadow(
                color: palette.ambientShadowColor.opacity(0.65),
                radius: 12,
                x: 0,
                y: 5
            )
            .scaleEffect(audioScale * hoverScale)
            .contentShape(Circle())
        }
        .frame(width: diameter, height: diameter)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    let screenMouse = NSEvent.mouseLocation
                    if dragStartMouse == nil {
                        dragStartMouse = screenMouse
                        dragStartOrigin = dragBridge.originProvider?()
                        didExceedDragThreshold = false
                        withAnimation(.easeOut(duration: 0.10)) {
                            isPressed = true
                        }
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
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                        isPressed = false
                    }
                    if wasDrag {
                        dragBridge.onDragEnd?()
                    } else {
                        NativeHUDInteraction.handleOrbTap(state: state)
                    }
                }
        )
        .onHover { hovering in
            onOrbHoverChange(hovering)
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Copilot Skydive")
        .help(orbHelpText)
        .animation(.easeOut(duration: 0.12), value: state.audioRMS)
        .animation(.easeInOut(duration: 0.22), value: state.phase)
        .animation(.spring(response: 0.24, dampingFraction: 0.80), value: isHovered)
    }

    @ViewBuilder
    private func orbInteriorAtmosphere(palette: GlassPalette, glowColor: Color) -> some View {
        switch state.phase {
        case .listening:
            let edgeOpacity = 0.30 + Double(clampedAudio) * 0.24
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.42, green: 0.88, blue: 1.00).opacity(0.10 + Double(clampedAudio) * 0.14),
                            Color(red: 0.20, green: 0.72, blue: 1.00).opacity(edgeOpacity),
                            Color(red: 0.32, green: 0.56, blue: 1.00).opacity(edgeOpacity * 0.9)
                        ],
                        center: .center,
                        startRadius: diameter * 0.12,
                        endRadius: diameter * 0.52
                    )
                )
        case .thinking, .working:
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.34, green: 0.78, blue: 1.00).opacity(0.18),
                            Color(red: 0.14, green: 0.52, blue: 1.00).opacity(0.42),
                            Color(red: 0.42, green: 0.36, blue: 1.00).opacity(0.36)
                        ],
                        center: .center,
                        startRadius: diameter * 0.10,
                        endRadius: diameter * 0.52
                    )
                )
        case .responding:
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            palette.accentCyan.opacity(0.10),
                            palette.accentBlue.opacity(0.24)
                        ],
                        center: .center,
                        startRadius: diameter * 0.14,
                        endRadius: diameter * 0.52
                    )
                )
        case .muted:
            Circle()
                .fill(palette.accentAmber.opacity(0.12))
        case .idle, .composing:
            Color.clear
        }
    }

    @ViewBuilder
    private func orbOuterAura(palette: GlassPalette, glowColor: Color) -> some View {
        if isWorkingFlow {
            // Smooth circulating chromatic halo only during active thinking/working phases (zero idle timer cost)
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let angle = Angle.degrees((t * 84.0).truncatingRemainder(dividingBy: 360.0))
                let breath = 1.0 + 0.035 * sin(t * 3.4)

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(red: 0.16, green: 0.60, blue: 1.00).opacity(0.38),
                                    Color(red: 0.44, green: 0.42, blue: 1.00).opacity(0.14),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: diameter * 0.38,
                                endRadius: diameter * 0.72
                            )
                        )
                        .frame(width: diameter + 18, height: diameter + 18)
                        .scaleEffect(breath)

                    Circle()
                        .stroke(
                            AngularGradient(
                                colors: [
                                    Color(red: 0.16, green: 0.84, blue: 1.00).opacity(0.92),
                                    Color(red: 0.18, green: 0.48, blue: 1.00).opacity(0.75),
                                    Color(red: 0.58, green: 0.40, blue: 1.00).opacity(0.82),
                                    Color.white.opacity(0.65),
                                    Color(red: 0.16, green: 0.84, blue: 1.00).opacity(0.92)
                                ],
                                center: .center,
                                angle: angle
                            ),
                            lineWidth: 2.0
                        )
                        .frame(width: diameter + 5, height: diameter + 5)
                        .blur(radius: 1.0)
                }
            }
        } else if state.phase == .listening {
            // Audio-RMS reactive cyan-azure halo
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                glowColor.opacity(0.28 + Double(clampedAudio) * 0.30),
                                glowColor.opacity(0.08 + Double(clampedAudio) * 0.12),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: diameter * 0.40,
                            endRadius: diameter * 0.74
                        )
                    )
                    .frame(width: diameter + 18, height: diameter + 18)
                    .scaleEffect(1.0 + clampedAudio * 0.16)

                Circle()
                    .stroke(glowColor.opacity(0.45 + Double(clampedAudio) * 0.40), lineWidth: 1.6)
                    .frame(width: diameter + 5, height: diameter + 5)
                    .scaleEffect(1.0 + clampedAudio * 0.10)
                    .blur(radius: 0.8)
            }
        } else if state.phase == .responding {
            Circle()
                .stroke(palette.accentCyan.opacity(0.48), lineWidth: 1.5)
                .frame(width: diameter + 5, height: diameter + 5)
                .blur(radius: 0.9)
        } else if state.phase == .muted {
            Circle()
                .stroke(palette.accentAmber.opacity(0.42), lineWidth: 1.2)
                .frame(width: diameter + 4, height: diameter + 4)
        } else if isHovered {
            Circle()
                .stroke(palette.rimTopLeading.opacity(0.65), lineWidth: 1.0)
                .frame(width: diameter + 4, height: diameter + 4)
        }
    }
}

// MARK: - Micro Status Pill (24pt Compact Frosted Capsule Directly Below Orb)

private struct NativeHUDStatusPillView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let presentation: NativeHUDStatusPillPresentation

    @State private var isHovering = false

    private var pillTint: NSColor? {
        switch presentation.indicatorStyle {
        case .error:
            return NSColor.systemRed.withAlphaComponent(0.14)
        case .muted:
            return NSColor.systemOrange.withAlphaComponent(0.10)
        case .audioReactive, .pulsing:
            return nil
        }
    }

    private var helpText: String {
        switch presentation.tapAction {
        case .stopVoice:
            return "点击停止语音"
        case .interrupt:
            let detail = state.statusText.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "点击中断当前操作 (Esc)" : "\(detail) · 点击中断 (Esc)"
        case .dismissError:
            return "点击关闭提示"
        }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let cornerRadius = ComposerPanelController.Metrics.statusPillHeight * 0.5

        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                NativeHUDInteraction.handleStatusPillTap(presentation: presentation, state: state)
            }
        } label: {
            HStack(spacing: 7) {
                Text(presentation.label)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(
                        presentation.indicatorStyle == .error ? palette.accentCoral : palette.primaryText
                    )
                    .lineLimit(1)
                    .truncationMode(presentation.isLiveTranscript ? .head : .tail)
                    .frame(maxWidth: presentation.maxDisplayWidth - 34, alignment: .leading)
                    .fixedSize(horizontal: !presentation.requiresExpandedWidth, vertical: false)

                NativeHUDStatusIndicatorDot(
                    style: presentation.indicatorStyle,
                    phase: state.phase,
                    audioLevel: state.audioRMS,
                    isHovering: isHovering
                )
            }
            .padding(.leading, 11)
            .padding(.trailing, 4.5)
            .frame(height: ComposerPanelController.Metrics.statusPillHeight)
            .background(
                Capsule()
                    .fill(
                        palette.isDark
                            ? Color(red: 0.11, green: 0.13, blue: 0.18).opacity(0.46)
                            : Color.white.opacity(0.56)
                    )
            )
            .contentShape(Capsule())
            .liquidGlassPlatter(
                cornerRadius: cornerRadius,
                tint: pillTint,
                clearStyle: false,
                interactive: true,
                shadowScale: 0.36
            )
            .scaleEffect(isHovering ? 1.03 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.13)) {
                isHovering = hovering
            }
        }
        .help(helpText)
    }
}

/// Compact right-side circular status indicator / stop micro-button inside the 24pt status pill.
private struct NativeHUDStatusIndicatorDot: View {
    @Environment(\.colorScheme) private var colorScheme
    let style: NativeHUDStatusPillPresentation.IndicatorStyle
    let phase: AgentPhase
    let audioLevel: Float
    let isHovering: Bool

    @State private var pulsing = false

    private var clampedAudio: CGFloat {
        CGFloat(min(max(audioLevel, 0), 1.0))
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let dotFill = palette.isDark ? Color.white.opacity(0.94) : Color(white: 0.08)
        let stopGlyphFill = palette.isDark ? Color(white: 0.10) : Color.white

        switch style {
        case .audioReactive:
            let ringScale: CGFloat = 1.0 + clampedAudio * 0.24
            ZStack {
                Circle()
                    .fill(palette.accentCyan.opacity(0.18 + Double(clampedAudio) * 0.36))
                    .frame(width: 16, height: 16)
                    .scaleEffect(ringScale)

                Circle()
                    .fill(isHovering ? palette.accentCoral : dotFill)
                    .frame(width: 16, height: 16)

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isHovering ? Color.white : stopGlyphFill)
                    .frame(width: 5.5, height: 5.5)
                    .scaleEffect(1.0 + clampedAudio * 0.14)
            }
            .frame(width: 16, height: 16)
            .animation(.easeOut(duration: 0.10), value: audioLevel)

        case .pulsing:
            let auraColor: Color = (phase == .responding) ? palette.accentCyan : palette.accentBlue
            ZStack {
                Circle()
                    .fill(auraColor.opacity(pulsing ? 0.12 : 0.36))
                    .frame(width: 16, height: 16)
                    .scaleEffect(pulsing ? 1.32 : 0.96)

                Circle()
                    .fill(isHovering ? palette.accentCoral : dotFill)
                    .frame(width: 16, height: 16)

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isHovering ? Color.white : stopGlyphFill)
                    .frame(width: 5.5, height: 5.5)
            }
            .frame(width: 16, height: 16)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }

        case .muted:
            ZStack {
                Circle()
                    .fill(palette.accentAmber.opacity(0.22))
                    .frame(width: 15, height: 15)
                Circle()
                    .fill(palette.accentAmber)
                    .frame(width: 7, height: 7)
            }
            .frame(width: 15, height: 15)

        case .error:
            ZStack {
                Circle()
                    .fill(palette.accentCoral.opacity(0.18))
                    .frame(width: 15, height: 15)
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(palette.accentCoral)
            }
            .frame(width: 15, height: 15)
        }
    }
}

// MARK: - Inline Single-Line Text Composer (⌥K / Hover Keyboard Morph)

private struct NativeHUDTextComposerBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    var isInputFocused: FocusState<Bool>.Binding

    private var trimmedInput: String {
        state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let barHeight: CGFloat = 44
        let cornerRadius = barHeight * 0.5

        HStack(spacing: 9) {
            // Left mini brand orb — click switches seamlessly back to voice
            Button {
                VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
            } label: {
                BrandMarkView(
                    phase: state.phase,
                    audioLevel: state.audioRMS,
                    size: 28,
                    showPhaseRing: false
                )
                .scaleEffect(1.06)
                .frame(width: 28, height: 28)
                .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("切换语音输入 (\(state.voiceHotkeyLabel))")

            TextField("输入指令或提问，Enter 发送…", text: $state.composerText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(palette.primaryText)
                .focused(isInputFocused)
                .onSubmit {
                    submitText()
                }

            if trimmedInput.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                        NativeHUDInteraction.dismissTextComposing(state: state)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.iconMuted)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(palette.controlFill)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(palette.controlBorder, lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .help("收起文字输入框 (Esc)")
            } else {
                Button {
                    submitText()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(palette.accentBlue)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(palette.accentBlue.opacity(0.65), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .help("发送指令 (Enter)")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 9)
        .frame(width: ComposerPanelController.Metrics.composingWidth, height: barHeight)
        .contentShape(Capsule())
        .liquidGlassPlatter(
            cornerRadius: cornerRadius,
            tint: nil,
            clearStyle: false,
            interactive: true,
            shadowScale: 0.72
        )
        .overlay(
            SubmittedInkOverlayView(
                cornerRadius: cornerRadius,
                isActive: state.phase == .thinking || state.phase == .working,
                trigger: state.submitInkTrigger
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .allowsHitTesting(false)
        )
        .frame(height: ComposerPanelController.Metrics.composingHeight)
    }

    private func submitText() {
        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
            _ = NativeHUDInteraction.submitComposerText(state: state)
        }
    }
}

// MARK: - Supporting Visual Primitives

private struct HoverMicroCircleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let systemName: String
    var tint: Color?
    var isProminentTint: Bool = false
    let helpText: String
    let onHoverChanged: (Bool) -> Void
    let action: () -> Void

    @State private var isHovering = false

    private let buttonSize: CGFloat = ComposerPanelController.Metrics.hoverControlButtonSize

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(foregroundColor(palette: palette))
                .frame(width: buttonSize, height: buttonSize)
                .background(
                    ZStack {
                        LiquidGlassBackground(
                            cornerRadius: buttonSize * 0.5,
                            tintColor: nil,
                            clearStyle: false,
                            interactive: true
                        )
                        Circle()
                            .fill(backgroundOverlay(palette: palette))
                    }
                    .clipShape(Circle())
                )
                .overlay(
                    Circle()
                        .strokeBorder(borderColor(palette: palette), lineWidth: 0.75)
                )
                .shadow(color: palette.contactShadowColor, radius: 3, x: 0, y: 1)
                .scaleEffect(isHovering ? 1.09 : 1.0)
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
            onHoverChanged(hovering)
        }
        .help(helpText)
    }

    private func foregroundColor(palette: GlassPalette) -> Color {
        if isProminentTint {
            return .white
        }
        if let tint {
            return tint
        }
        return isHovering ? palette.primaryText : palette.iconPrimary
    }

    private func backgroundOverlay(palette: GlassPalette) -> Color {
        if let tint {
            return tint.opacity(isProminentTint ? (isHovering ? 0.94 : 0.84) : (isHovering ? 0.24 : 0.15))
        }
        return isHovering ? palette.controlHoverFill : palette.controlFill
    }

    private func borderColor(palette: GlassPalette) -> Color {
        if let tint, isProminentTint {
            return tint.opacity(0.75)
        }
        return palette.controlBorder
    }
}
