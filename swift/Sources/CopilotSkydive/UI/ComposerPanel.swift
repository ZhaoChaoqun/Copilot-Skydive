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

/// Controls the signature polymorphic Skydive Composer floating panel (Collapsed Orb ↔ Expanded Pill ↔ Text Composing + Bottom Micro-Bar).
@MainActor
public final class ComposerPanelController {
    private let state: AppState
    private let focusCoordinator = ComposerFocusCoordinator()
    private let panel: FloatingKeyPanel
    private let hostingView: NSHostingView<ComposerRootView>
    private var cancellables = Set<AnyCancellable>()
    private var hasPositionedOnce = false
    private var anchorTopCenter: NSPoint = .zero
    private var isProgrammaticFrameChange = false
    private var programmaticAnimationCount = 0

    // Generous shadow padding so SwiftUI's ambient Liquid Glass shadow (radius 22, y +10) is never clipped.
    public enum Metrics {
        public static let padX: CGFloat = 28
        public static let padTop: CGFloat = 14
        public static let padBottom: CGFloat = 34
        public static let topMenuBarGap: CGFloat = 18

        public static let orbContentSize = CGSize(width: 68, height: 68)
        public static let pillWidth: CGFloat = 404
        public static let pillHeight: CGFloat = 56
        public static let composingWidth: CGFloat = 468
        public static let composingHeight: CGFloat = 108
        public static let microBarExtraHeight: CGFloat = 42
    }

    internal var panelFrame: NSRect { panel.frame }
    internal var currentAnchorTopCenter: NSPoint { anchorTopCenter }
    internal var hostingViewSizingOptions: NSHostingSizingOptions { hostingView.sizingOptions }
    internal var panelAppearanceName: NSAppearance.Name? { panel.appearance?.name }
    internal var panelAcceptsMouseMovedEvents: Bool { panel.acceptsMouseMovedEvents }

    public init(state: AppState) {
        self.state = state

        let initialSize = Self.panelSize(for: state)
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
            padX: Metrics.padX,
            padTop: Metrics.padTop,
            padBottom: Metrics.padBottom
        )
        let hostingView = NSHostingView(rootView: rootView)
        // Prevent AppKit Auto Layout from growing the NSPanel rightwards (keeping origin.x fixed)
        // when SwiftUI swaps between Orb / Pill / Composing sizes.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: initialSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.panel = panel
        self.hostingView = hostingView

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

    /// Drops Composer key focus cleanly while keeping the floating pill visible, and reactivates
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
        // Align visual capsule top (inside padTop) ~18pt below the menu bar and anchor top-center.
        anchorTopCenter = ActiveDisplayResolver.topCenterAnchor(for: visible)
        let targetSize = Self.panelSize(for: state)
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
            state.$lastError.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.resizePanelToFit(animated: true)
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

    private func handlePanelDidMove() {
        guard hasPositionedOnce else { return }
        guard !isProgrammaticFrameChange && programmaticAnimationCount == 0 else { return }
        // Only record a new anchor when the user is actively dragging the panel with the mouse.
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
    }

    private func handleEscape() {
        if state.phase == .working || state.phase == .thinking || state.phase == .responding {
            state.onInterrupt?()
        } else if state.isTextComposing {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                state.isTextComposing = false
                if state.phase == .composing {
                    state.phase = .idle
                }
            }
            releaseFocusAndRestoreExternalApp()
        }
    }

    private static func hasBottomMicroBar(for state: AppState) -> Bool {
        guard state.isExpanded else { return false }
        if state.phase == .working || state.phase == .thinking {
            return true
        }
        if state.lastError != nil && !state.isTextComposing {
            return true
        }
        if !state.isTextComposing && (state.phase == .idle || state.phase == .responding || state.phase == .muted) {
            return true
        }
        return false
    }

    internal static func panelSize(for state: AppState) -> CGSize {
        let contentSize: CGSize
        if !state.isExpanded {
            contentSize = Metrics.orbContentSize
        } else if state.isTextComposing {
            let extra = (state.phase == .working || state.phase == .thinking) ? Metrics.microBarExtraHeight : 0
            contentSize = CGSize(width: Metrics.composingWidth, height: Metrics.composingHeight + extra)
        } else {
            let extra = hasBottomMicroBar(for: state) ? Metrics.microBarExtraHeight : 0
            contentSize = CGSize(width: Metrics.pillWidth, height: Metrics.pillHeight + extra)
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

        let newSize = Self.panelSize(for: state)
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

        // Expand the transparent backing NSPanel immediately so SwiftUI's spring-expanding pill is never clipped.
        let isExpanding = targetFrame.width > current.width + 0.5 || targetFrame.height > current.height + 0.5
        applyPanelFrame(targetFrame, animated: animated && !isExpanding)
    }

    private func applyPanelFrame(_ targetFrame: NSRect, animated: Bool) {
        if animated && panel.isVisible {
            programmaticAnimationCount += 1
            isProgrammaticFrameChange = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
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

// MARK: - SwiftUI Polymorphic Composer Surface

private struct ComposerRootView: View {
    @ObservedObject var state: AppState
    @ObservedObject var focusCoordinator: ComposerFocusCoordinator
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat

    @FocusState private var isInputFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            if !state.isExpanded {
                CollapsedOrbView(state: state)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            } else {
                ExpandedPillView(state: state, isInputFocused: $isInputFocused)
                    .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))

                BottomMicroBarView(state: state)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.leading, padX)
        .padding(.trailing, padX)
        .padding(.top, padTop)
        .padding(.bottom, padBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: state.isExpanded)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: state.isTextComposing)
        .animation(.easeInOut(duration: 0.22), value: state.phase)
        .onChange(of: focusCoordinator.focusTick) { _, _ in
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: state.isTextComposing) { _, composing in
            if composing {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    isInputFocused = true
                }
            } else {
                isInputFocused = false
            }
        }
    }
}

public enum CollapsedOrbStyle {
    /// Collapsed orb floats purely transparently without a dark circular platter behind it.
    public static let usesDarkPlatter: Bool = false
    public static let orbDimension: CGFloat = 64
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

// MARK: - Collapsed Orb Mode (Borderless Floating Fluid Orb + Hover-Only Top-Left Close Button)

private struct CollapsedOrbView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    @State private var pulse = false
    @State private var isOrbHovering = false
    @State private var isCloseHovering = false

    private var isActivePhase: Bool {
        switch state.phase {
        case .listening, .thinking, .working, .responding:
            return true
        case .idle, .composing, .muted:
            return false
        }
    }

    private func ringColor(for palette: GlassPalette) -> Color {
        switch state.phase {
        case .listening:
            return palette.accentCyan
        case .working, .thinking:
            return palette.accentViolet
        case .responding:
            return palette.accentGreen
        case .muted:
            return palette.accentAmber
        default:
            return palette.accentBlue
        }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let activeRing = ringColor(for: palette)
        let closeFill = palette.isDark
            ? Color(white: 0.16, opacity: isCloseHovering ? 0.88 : 0.58)
            : Color.white.opacity(isCloseHovering ? 0.94 : 0.78)
        let showsCloseButton = CollapsedOrbStyle.shouldShowCloseButton(
            isOrbHovering: isOrbHovering,
            isCloseHovering: isCloseHovering
        )

        ZStack(alignment: .topLeading) {
            // Purely transparent floating brand badge (no dark circular platter / black border)
            Button {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    state.isExpanded = true
                }
            } label: {
                ZStack {
                    if isActivePhase {
                        RoundedRectangle(cornerRadius: 15.5, style: .continuous)
                            .stroke(activeRing.opacity(pulse ? 0.55 : 0.16), lineWidth: 2.0)
                            .frame(width: 60, height: 60)
                            .scaleEffect(pulse ? 1.06 + CGFloat(min(state.audioRMS, 0.8)) * 0.08 : 0.98)
                    }

                    BrandMarkView(
                        phase: state.phase,
                        audioLevel: state.audioRMS,
                        size: 52,
                        showPhaseRing: true
                    )
                    .scaleEffect(isOrbHovering ? 1.06 : 1.0)
                    .shadow(color: activeRing.opacity(isActivePhase ? 0.34 : 0.18), radius: 10, y: 2)
                }
                .frame(
                    width: ComposerPanelController.Metrics.orbContentSize.width,
                    height: ComposerPanelController.Metrics.orbContentSize.height
                )
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("展开 Copilot Skydive")

            // Top-left circular '×' dismiss button — hidden at rest, revealed cleanly on hover
            Button {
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
                            .fill(closeFill)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.controlBorder, lineWidth: 0.75)
                            )
                            .shadow(color: palette.contactShadowColor, radius: 3, y: 1)
                    )
            }
            .buttonStyle(.plain)
            .offset(x: 1, y: 1)
            .opacity(showsCloseButton ? 1 : 0)
            .scaleEffect(showsCloseButton ? (isCloseHovering ? 1.08 : 1.0) : 0.85)
            .allowsHitTesting(showsCloseButton)
            .animation(.easeOut(duration: 0.14), value: showsCloseButton)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) {
                    isCloseHovering = hovering
                }
            }
            .help("隐藏悬浮球")
        }
        .frame(
            width: ComposerPanelController.Metrics.orbContentSize.width,
            height: ComposerPanelController.Metrics.orbContentSize.height
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isOrbHovering = hovering
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .onDisappear {
            isOrbHovering = false
            isCloseHovering = false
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

// MARK: - Expanded Pill Mode (Voice / Status / Inline Text Composing)

private struct ExpandedPillView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    var isInputFocused: FocusState<Bool>.Binding

    private var canInterrupt: Bool {
        state.phase == .thinking || state.phase == .working || state.phase == .responding
    }

    private var showMuteControl: Bool {
        state.isVoiceActive
    }

    private var pillCornerRadius: CGFloat {
        state.isTextComposing ? 24 : 28
    }

    private var pillWidth: CGFloat {
        state.isTextComposing ? 468 : 404
    }

    private var pillTint: NSColor? {
        switch state.phase {
        case .listening:
            return NSColor.systemCyan.withAlphaComponent(0.10)
        case .muted:
            return NSColor.systemOrange.withAlphaComponent(0.10)
        default:
            return nil
        }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)

        VStack(spacing: 0) {
            // Top / Primary Row (56pt)
            HStack(spacing: 10) {
                orbToggleButton(palette: palette)

                centerContent(palette: palette)
                    .frame(maxWidth: .infinity, alignment: .leading)

                rightControls(palette: palette)
            }
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .frame(height: 56)

            // Polymorphic Inline Text Composing Tray
            if state.isTextComposing {
                Divider()
                    .overlay(palette.hairline)
                    .padding(.horizontal, 14)

                HStack(spacing: 8) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.iconMuted)

                    TextField("输入指令或提问，按 Enter 发送…", text: $state.composerText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.primaryText)
                        .focused(isInputFocused)
                        .onSubmit {
                            submitComposerText()
                        }

                    Button {
                        submitComposerText()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(trimmedInput.isEmpty ? palette.iconMuted : Color.white)
                            .frame(width: 26, height: 26)
                            .background(
                                Circle()
                                    .fill(
                                        trimmedInput.isEmpty
                                            ? palette.controlFill
                                            : palette.accentBlue
                                    )
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        trimmedInput.isEmpty
                                            ? palette.controlBorder
                                            : palette.accentBlue.opacity(0.65),
                                        lineWidth: 0.8
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedInput.isEmpty)
                    .help("发送指令 (Enter)")
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.inputFieldFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(palette.inputFieldBorder, lineWidth: 0.85)
                        )
                )
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
        }
        .frame(width: pillWidth)
        .liquidGlassPlatter(cornerRadius: pillCornerRadius, tint: pillTint, interactive: true)
        .overlay(
            SubmittedInkOverlayView(
                cornerRadius: pillCornerRadius,
                isActive: state.phase == .thinking || state.phase == .working,
                trigger: state.submitInkTrigger
            )
            .clipShape(RoundedRectangle(cornerRadius: pillCornerRadius, style: .continuous))
            .allowsHitTesting(false)
        )
    }

    private var trimmedInput: String {
        state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitComposerText() {
        let prompt = trimmedInput
        guard !prompt.isEmpty else { return }
        state.triggerSubmittedInk()
        state.onSubmitText?(prompt)
    }

    private func orbToggleButton(palette: GlassPalette) -> some View {
        Button {
            state.onToggleVoice?()
        } label: {
            ZStack {
                if state.phase == .listening || state.phase == .working || state.phase == .thinking {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .stroke(
                            state.phase == .listening
                                ? palette.accentCyan.opacity(0.55)
                                : palette.accentViolet.opacity(0.55),
                            lineWidth: 1.5
                        )
                        .frame(width: 40, height: 40)
                }
                BrandMarkView(
                    phase: state.phase,
                    audioLevel: state.audioRMS,
                    size: 32,
                    showPhaseRing: true
                )
            }
            .frame(width: 40, height: 40)
            .contentShape(RoundedRectangle(cornerRadius: 10.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(state.isVoiceActive ? "停止语音会话 (\(state.voiceHotkeyLabel))" : "开启语音会话 (\(state.voiceHotkeyLabel))")
    }

    @ViewBuilder
    private func centerContent(palette: GlassPalette) -> some View {
        if state.phase == .listening && !state.isTextComposing {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    PulsingStatusDot(color: palette.accentCyan)

                    Text(state.liveTranscript.isEmpty ? state.statusText : state.liveTranscript)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                AudioWaveformBarsView(audioLevel: state.audioRMS)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if state.phase == .working || state.phase == .thinking {
                        PulsingStatusDot(color: palette.accentViolet)
                    } else if state.phase == .responding {
                        PulsingStatusDot(color: palette.accentGreen)
                    } else if state.phase == .muted {
                        Circle()
                            .fill(palette.accentAmber)
                            .frame(width: 6, height: 6)
                    }

                    Text(primaryCenterText)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if let subtitle = secondaryCenterText {
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    private var primaryCenterText: String {
        if state.isTextComposing {
            return state.statusText.isEmpty ? "键入指令 · Enter 发送" : state.statusText
        }
        return state.statusText
    }

    private var secondaryCenterText: String? {
        if state.isTextComposing {
            return "Esc 返回"
        }
        if !state.liveTranscript.isEmpty && state.phase != .idle {
            return state.liveTranscript
        }
        if !state.taskStatusSummary.isEmpty {
            return state.taskStatusSummary
        }
        return nil
    }

    private func rightControls(palette: GlassPalette) -> some View {
        let micUI = VoiceMicButtonPresentation.resolve(
            isVoiceActive: state.isVoiceActive,
            isMuted: state.isMuted,
            hotkeyLabel: state.voiceHotkeyLabel
        )
        let micTint: Color? = micUI.isLit
            ? palette.accentCyan
            : (micUI.isMutedStyle ? palette.accentAmber : nil)

        return HStack(spacing: 6) {
            // Voice toggle button (ALWAYS visible; ONLY lit when voice is actively recording)
            GlassCircleIconButton(
                systemName: micUI.systemName,
                tint: micTint,
                isProminentTint: micUI.isLit,
                helpText: micUI.helpText
            ) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
                }
            }

            // Mute toggle (shown only while voice session is active)
            if showMuteControl {
                GlassCircleIconButton(
                    systemName: state.isMuted ? "speaker.slash.fill" : "mic.slash",
                    tint: state.isMuted ? palette.accentAmber : nil,
                    isProminentTint: state.isMuted,
                    helpText: state.isMuted ? "取消静音" : "静音麦克风"
                ) {
                    state.onToggleMute?()
                }
            }

            // Keyboard / text composer toggle (ALWAYS visible; highlighted when composing)
            GlassCircleIconButton(
                systemName: "keyboard",
                tint: state.isTextComposing ? palette.accentBlue : nil,
                isProminentTint: state.isTextComposing,
                helpText: state.isTextComposing ? "收起文字输入框 (Esc)" : "键入文字指令 (⌥K)"
            ) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    VoiceMicButtonPresentation.handleKeyboardButtonTap(state: state)
                }
            }

            // Stop / Interrupt button (when thinking / working / responding)
            if canInterrupt {
                GlassCircleIconButton(
                    systemName: "stop.fill",
                    tint: palette.accentCoral,
                    isProminentTint: true,
                    helpText: "中断当前操作 (Esc)"
                ) {
                    state.onInterrupt?()
                }
            }

            // Collapse to Orb button
            GlassCircleIconButton(
                systemName: "chevron.up",
                tint: nil,
                helpText: "收起为悬浮球"
            ) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    state.isTextComposing = false
                    state.isExpanded = false
                }
            }
        }
    }
}

// MARK: - Bottom Micro-Bar (ClickPausePill / Quick-Action Micro-Chips)

private struct BottomMicroBarView: View {
    @ObservedObject var state: AppState

    var body: some View {
        Group {
            if state.phase == .working || state.phase == .thinking {
                ClickPausePill {
                    state.onInterrupt?()
                }
            } else if let error = state.lastError, !error.isEmpty, !state.isTextComposing {
                ErrorMicroPill(message: error) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        state.lastError = nil
                    }
                }
            } else if !state.isTextComposing && (state.phase == .idle || state.phase == .responding || state.phase == .muted) {
                HStack(spacing: 8) {
                    QuickActionChip(title: "总结屏幕", icon: "sparkles") {
                        state.triggerSubmittedInk()
                        state.onSubmitText?("总结当前屏幕内容并提取关键要点")
                    }
                    QuickActionChip(title: "检查待办", icon: "checklist") {
                        state.triggerSubmittedInk()
                        state.onSubmitText?("检查当前屏幕上的待办事项与优先处理项")
                    }
                    QuickActionChip(title: "历史笔记", icon: "note.text") {
                        state.onOpenNotes?()
                    }
                }
            }
        }
    }
}

private struct ClickPausePill: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            HStack(spacing: 8) {
                PulsingStatusDot(color: palette.accentCoral)

                Text("按 Esc 或点击暂停")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.primaryText)

                Text("ESC")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.controlFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(palette.controlBorder, lineWidth: 0.65)
                            )
                    )
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .contentShape(Capsule())
            .liquidGlassPlatter(
                cornerRadius: 16,
                tint: NSColor.systemRed.withAlphaComponent(isHovering ? 0.16 : 0.11),
                interactive: true
            )
            .scaleEffect(isHovering ? 1.02 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }
}

private struct ErrorMicroPill: View {
    @Environment(\.colorScheme) private var colorScheme
    let message: String
    let dismiss: () -> Void

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: dismiss) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentCoral)
                Text(message)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(palette.iconMuted)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: 380, minHeight: 30, maxHeight: 30)
            .liquidGlassPlatter(
                cornerRadius: 15,
                tint: NSColor.systemRed.withAlphaComponent(0.14),
                interactive: true
            )
        }
        .buttonStyle(.plain)
    }
}

private struct QuickActionChip: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let icon: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.iconPrimary)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.primaryText)
            }
            .padding(.horizontal, 11.5)
            .frame(height: 30)
            .background(
                Capsule()
                    .fill(isHovering ? palette.chipHoverFill : Color.clear)
            )
            .contentShape(Capsule())
            .liquidGlassPlatter(
                cornerRadius: 15,
                tint: nil,
                clearStyle: true,
                interactive: true
            )
            .scaleEffect(isHovering ? 1.03 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - Supporting Visual Primitives

private struct GlassCircleIconButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let systemName: String
    var tint: Color?
    var isProminentTint: Bool = false
    let helpText: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(foregroundColor(palette: palette))
                .frame(width: 30, height: 30)
                .background(
                    Circle()
                        .fill(backgroundFill(palette: palette))
                )
                .overlay(
                    Circle()
                        .strokeBorder(borderColor(palette: palette), lineWidth: 0.85)
                )
                .scaleEffect(isHovering ? 1.06 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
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

    private func backgroundFill(palette: GlassPalette) -> Color {
        if let tint {
            return tint.opacity(isProminentTint ? (isHovering ? 0.92 : 0.82) : (isHovering ? 0.22 : 0.14))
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

/// 7 animated vertical glass waveform bars driven by live `audioRMS`.
private struct AudioWaveformBarsView: View {
    @Environment(\.colorScheme) private var colorScheme
    let audioLevel: Float

    private let barWeights: [Double] = [0.42, 0.72, 0.96, 1.0, 0.88, 0.68, 0.40]
    private let barPhases: [Double] = [0.0, 0.85, 1.7, 2.55, 3.4, 4.25, 5.1]

    var body: some View {
        let palette = GlassPalette(colorScheme)

        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let level = Double(max(0.08, min(audioLevel, 1.0)))

            HStack(spacing: 3) {
                ForEach(0..<7, id: \.self) { index in
                    let wave = 0.55 + 0.45 * sin(t * 7.5 + barPhases[index])
                    let normalized = min(1.0, max(0.18, level * barWeights[index] * (0.65 + 0.65 * wave)))
                    let barHeight = 6.0 + normalized * 20.0

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    palette.accentCyan,
                                    palette.accentViolet.opacity(0.85)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 3, height: barHeight)
                }
            }
            .frame(height: 28)
        }
    }
}

private struct PulsingStatusDot: View {
    let color: Color
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(pulsing ? 0.15 : 0.45))
                .frame(width: 12, height: 12)
                .scaleEffect(pulsing ? 1.35 : 0.8)
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}
