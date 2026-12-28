import AppKit
import Combine
import CoreGraphics
import SwiftUI

/// Non-activating borderless transparent floating panel for the Bottom Narration Capsule
/// and its lightweight hover-revealed close button.
/// Never steals keyboard focus from the active macOS app or Composer HUD.
private final class NarrationCapsuleFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Pure, unit-testable layout metrics and hit-testing helpers for the Bottom Narration Capsule panel.
public enum NarrationCapsuleLayout {
    public static let fontSize: CGFloat = 20.0
    public static let horizontalPadding: CGFloat = 16.0
    public static let verticalPadding: CGFloat = 7.0
    public static let bottomOffsetAboveVisibleFrame: CGFloat = 68.0
    public static let maxWidthCap: CGFloat = 680.0
    public static let horizontalScreenInset: CGFloat = 160.0

    /// Asymmetric transparent padding around the settled pill inside the `NSPanel`:
    /// - Leading/top/bottom accommodate drop shadow and `4pt` natural-exit blur.
    /// - Trailing (`56pt`) accommodates the detached liquid-metaball solid black circle `⚫` (~26–36pt overhang) without clipping.
    public static let leadingPad: CGFloat = 18.0
    public static let topPad: CGFloat = 18.0
    public static let bottomPad: CGFloat = 18.0
    public static let trailingOverhangPad: CGFloat = 56.0

    /// Tiny interactive `×` close-button panel dimensions (matching `InkCloseHitTester.closeButtonSize`).
    public static let closeButtonSize: CGFloat = 24.0
    public static let closeButtonHoverSlop: CGFloat = 4.0

    public static func maxCapsuleWidth(forVisibleWidth visibleWidth: CGFloat) -> CGFloat {
        max(220.0, min(maxWidthCap, visibleWidth - horizontalScreenInset))
    }

    public static func maxTextWidth(forVisibleWidth visibleWidth: CGFloat) -> CGFloat {
        max(120.0, maxCapsuleWidth(forVisibleWidth: visibleWidth) - horizontalPadding * 2.0)
    }

    /// Computes the AppKit screen rect for the tightly-sized `NSPanel` so the **pill itself**
    /// (excluding the asymmetric trailing metaball overhang) sits horizontally centered on `visibleFrame`
    /// and `68pt` above `visibleFrame.minY` (above the macOS Dock).
    public static func panelFrame(
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGRect {
        let clampedPillW = min(
            maxCapsuleWidth(forVisibleWidth: visibleFrame.width),
            max(48.0, pillSize.width)
        )
        let clampedPillH = max(36.0, pillSize.height)

        let panelW = ceil(clampedPillW + leadingPad + trailingOverhangPad)
        let panelH = ceil(clampedPillH + topPad + bottomPad)

        let idealX = round(visibleFrame.midX - (leadingPad + clampedPillW * 0.5))
        let minX = visibleFrame.minX + 8.0
        let maxX = max(minX, visibleFrame.maxX - panelW - 8.0)
        let originX = min(max(idealX, minX), maxX)

        let idealY = round(visibleFrame.minY + bottomOffsetAboveVisibleFrame - bottomPad)
        let minY = visibleFrame.minY + 8.0
        let maxY = max(minY, visibleFrame.maxY - panelH - 8.0)
        let originY = min(max(idealY, minY), maxY)

        return CGRect(x: originX, y: originY, width: panelW, height: panelH)
    }

    /// Computes the exact on-screen AppKit bounding rect of the **visible pill** inside `panelFrame`,
    /// excluding the `56pt` transparent trailing metaball overhang and transparent shadow margins.
    public static func pillScreenRect(
        panelFrame: CGRect,
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGRect {
        let clampedPillW = min(
            maxCapsuleWidth(forVisibleWidth: visibleFrame.width),
            max(48.0, pillSize.width)
        )
        let clampedPillH = max(36.0, pillSize.height)
        let pillX = panelFrame.minX + leadingPad
        let pillY = panelFrame.maxY - topPad - clampedPillH
        return CGRect(x: pillX, y: pillY, width: clampedPillW, height: clampedPillH)
    }

    /// Computes the AppKit screen rect for the tiny `24×24pt` hover-revealed close-button panel
    /// anchored at the top-right corner of `pillRect` (overlapping the corner slightly so moving from
    /// the pill to the close button never crosses an empty gap), clamped within `visibleFrame`.
    public static func closeButtonFrame(
        forPillRect pillRect: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let sz = closeButtonSize
        let half = sz * 0.5
        let idealCenterX = pillRect.maxX + 2.0
        let idealCenterY = pillRect.maxY + 2.0
        let minX = visibleFrame.minX + 4.0
        let maxX = max(minX, visibleFrame.maxX - sz - 4.0)
        let minY = visibleFrame.minY + 4.0
        let maxY = max(minY, visibleFrame.maxY - sz - 4.0)
        let originX = min(max(round(idealCenterX - half), minX), maxX)
        let originY = min(max(round(idealCenterY - half), minY), maxY)
        return CGRect(x: originX, y: originY, width: sz, height: sz)
    }

    /// Pure hit-test determining whether an AppKit pointer coordinate is hovering the visible pill
    /// (excluding the `56pt` transparent trailing overhang) or the active `24×24pt` close-button panel.
    public static func isPointerHovering(
        appKitPoint: CGPoint,
        pillRect: CGRect,
        closeButtonFrame: CGRect,
        isCloseButtonVisible: Bool
    ) -> Bool {
        if pillRect.contains(appKitPoint) {
            return true
        }
        if isCloseButtonVisible
            && closeButtonFrame.insetBy(dx: -closeButtonHoverSlop, dy: -closeButtonHoverSlop).contains(appKitPoint) {
            return true
        }
        return false
    }

    /// Resolves the target display's `visibleFrame`, preferring `preferredDisplayID` (`state.activeCapturedDisplayID`)
    /// over the physical mouse screen, with safe fallback to mouse/main/first screen when `preferredDisplayID == 0` or disconnected.
    public static func targetVisibleFrame(
        preferredDisplayID: CGDirectDisplayID,
        mouseLocation: CGPoint,
        screens: [ActiveDisplayResolver.ScreenDescriptor],
        mainScreenIndex: Int? = nil
    ) -> CGRect? {
        guard let index = ActiveDisplayResolver.resolvedScreenIndex(
            preferredDisplayID: preferredDisplayID,
            mouseLocation: mouseLocation,
            screens: screens,
            mainScreenIndex: mainScreenIndex
        ), screens.indices.contains(index) else {
            return nil
        }
        return screens[index].visibleFrame
    }
}

/// Pure, unit-testable high-contrast monochrome palette for the Bottom Narration Capsule & hover close button,
/// matching `ink text1` auto-contrast 1:1 across dark (`luma < 0.35`) and light (`luma >= 0.35`) backdrops.
public struct NarrationCapsuleAppearance: Equatable, Sendable {
    public let usesLightPill: Bool
    public let textColor: Color
    public let pillFillColor: Color
    public let dotHoleColor: Color
    public let closeButtonFill: Color
    public let closeButtonHoverFill: Color
    public let closeButtonBorder: Color
    public let closeButtonHoverBorder: Color
    public let closeButtonIconColor: Color

    public static func resolve(usesLightPill: Bool) -> NarrationCapsuleAppearance {
        if usesLightPill {
            return NarrationCapsuleAppearance(
                usesLightPill: true,
                textColor: .black,
                pillFillColor: .white,
                dotHoleColor: .black,
                closeButtonFill: Color.white.opacity(0.92),
                closeButtonHoverFill: Color.white.opacity(0.98),
                closeButtonBorder: Color.black.opacity(0.22),
                closeButtonHoverBorder: Color.black.opacity(0.38),
                closeButtonIconColor: Color.black.opacity(0.88)
            )
        } else {
            return NarrationCapsuleAppearance(
                usesLightPill: false,
                textColor: .white,
                pillFillColor: .black,
                dotHoleColor: .white,
                closeButtonFill: Color.black.opacity(0.84),
                closeButtonHoverFill: Color.black.opacity(0.94),
                closeButtonBorder: Color.white.opacity(0.30),
                closeButtonHoverBorder: Color.white.opacity(0.48),
                closeButtonIconColor: Color.white.opacity(0.94)
            )
        }
    }
}

@MainActor
private final class NarrationCapsuleViewModel: ObservableObject {
    @Published var text: String = ""
    @Published var isVisible: Bool = false
    @Published var isStreaming: Bool = false
    @Published var generation: UInt64 = 0
    @Published var activeExitKind: NarrationExitKind? = nil
    @Published var activeExitStartTime: TimeInterval? = nil
    @Published var maxTextWidth: CGFloat = 648.0
    @Published var usesLightPill: Bool = false
    let policy: NarrationAutoDismissPolicy

    init(policy: NarrationAutoDismissPolicy) {
        self.policy = policy
    }

    func apply(machine: NarrationCapsuleStateMachine, maxTextWidth: CGFloat, usesLightPill: Bool) {
        let nextText = machine.visibleText ?? ""
        if text != nextText { text = nextText }
        if isVisible != machine.isVisible { isVisible = machine.isVisible }
        let nextStreaming: Bool = {
            if case .streaming = machine.phase { return true }
            return false
        }()
        if isStreaming != nextStreaming { isStreaming = nextStreaming }
        if generation != machine.generation { generation = machine.generation }

        let nextKind = machine.activeExit?.kind
        let nextStart = machine.activeExit?.startedAt
        if activeExitKind != nextKind { activeExitKind = nextKind }
        if activeExitStartTime != nextStart { activeExitStartTime = nextStart }

        if abs(self.maxTextWidth - maxTextWidth) > 0.5 {
            self.maxTextWidth = maxTextWidth
        }
        if self.usesLightPill != usesLightPill {
            self.usesLightPill = usesLightPill
        }
    }
}

@MainActor
private final class NarrationCloseButtonModel: ObservableObject {
    @Published var isHoveringButton: Bool = false
    @Published var usesLightPill: Bool = false
}

private struct NarrationPillSizeKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 1 && next.height > 1 {
            value = next
        }
    }
}

/// Pure visual root view hosted in the permanently click-through main narration `NSPanel`.
private struct NarrationCapsuleRootView: View {
    @ObservedObject var model: NarrationCapsuleViewModel
    let onMeasuredPillSize: (CGSize) -> Void

    private var isNaturalTimeoutExiting: Bool {
        model.activeExitKind == .naturalTimeout && model.activeExitStartTime != nil
    }

    private var wipeExitStartTime: TimeInterval? {
        guard model.activeExitKind == .activeInterrupt else { return nil }
        return model.activeExitStartTime
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            if model.isVisible && !model.text.isEmpty {
                TimelineView(.animation(paused: !isNaturalTimeoutExiting)) { timeline in
                    let exitSnap: NarrationExitSnapshot? = {
                        guard isNaturalTimeoutExiting, let start = model.activeExitStartTime else {
                            return nil
                        }
                        let elapsed = max(0.0, timeline.date.timeIntervalSinceReferenceDate - start)
                        return model.policy.evaluateExit(kind: .naturalTimeout, elapsed: elapsed)
                    }()

                    let appearance = NarrationCapsuleAppearance.resolve(usesLightPill: model.usesLightPill)
                    InkTextPillAnimatedView(
                        text: model.text,
                        font: .system(size: NarrationCapsuleLayout.fontSize, weight: .regular, design: .default),
                        nsFontWeight: .regular,
                        fontSize: NarrationCapsuleLayout.fontSize,
                        fontName: nil,
                        textColor: appearance.textColor,
                        pillFillColor: appearance.pillFillColor,
                        dotHoleColor: appearance.dotHoleColor,
                        isTransparentBG: false,
                        maxTextWidth: model.maxTextWidth,
                        horizontalPadding: NarrationCapsuleLayout.horizontalPadding,
                        verticalPadding: NarrationCapsuleLayout.verticalPadding,
                        multilineAlignment: .center,
                        isStreaming: model.isStreaming,
                        wipeExitStartTime: wipeExitStartTime,
                        timing: model.policy.inkTiming
                    )
                    .id(model.generation)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: NarrationPillSizeKey.self, value: proxy.size)
                        }
                    )
                    .scaleEffect(exitSnap?.scale ?? 1.0, anchor: .center)
                    .blur(radius: exitSnap?.blurRadius ?? 0.0)
                    .opacity(exitSnap?.opacity ?? 1.0)
                }
                .padding(.leading, NarrationCapsuleLayout.leadingPad)
                .padding(.top, NarrationCapsuleLayout.topPad)
                .padding(.bottom, NarrationCapsuleLayout.bottomPad)
                .padding(.trailing, NarrationCapsuleLayout.trailingOverhangPad)
            }
        }
        .onPreferenceChange(NarrationPillSizeKey.self) { size in
            guard size.width > 1 && size.height > 1 else { return }
            onMeasuredPillSize(size)
        }
    }
}

/// Tiny `24×24pt` interactive `×` close-button view hosted in its own separate non-activating panel,
/// matching `DesktopCanvasPanel`'s `InkClosePanel` pattern so the main narration capsule remains
/// 100% click-through at all times.
private struct NarrationCloseButtonView: View {
    @ObservedObject var model: NarrationCloseButtonModel
    let onHoverChanged: (Bool) -> Void
    let onManualClose: () -> Void

    var body: some View {
        let appearance = NarrationCapsuleAppearance.resolve(usesLightPill: model.usesLightPill)
        Button(action: onManualClose) {
            ZStack {
                Circle()
                    .fill(model.isHoveringButton ? appearance.closeButtonHoverFill : appearance.closeButtonFill)
                Circle()
                    .strokeBorder(
                        model.isHoveringButton ? appearance.closeButtonHoverBorder : appearance.closeButtonBorder,
                        lineWidth: 0.75
                    )
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(appearance.closeButtonIconColor)
            }
            .frame(width: 20, height: 20)
            .shadow(color: Color.black.opacity(0.30), radius: 3, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
        .frame(
            width: NarrationCapsuleLayout.closeButtonSize,
            height: NarrationCapsuleLayout.closeButtonSize
        )
        .contentShape(Circle())
        .help("关闭播报")
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }
}

/// Manages the bottom-center floating narration capsule `NSPanel` for `AppState.streamingAnswer`.
/// The main narration panel is permanently click-through (`ignoresMouseEvents = true`);
/// hover-pause and manual dismissal are driven by lightweight mouse-move monitoring plus a separate
/// tiny `24×24pt` close-button `NSPanel` (matching `DesktopCanvasPanel`'s `InkClosePanel` pattern).
/// Owned by `DesktopCanvasPanelController` so it shares the overlay lifecycle and active-screen tracking
/// without modifying `main.swift` or `ComposerPanel.swift`.
@MainActor
public final class NarrationCapsulePanelController {
    private let state: AppState
    private let policy: NarrationAutoDismissPolicy
    private let viewModel: NarrationCapsuleViewModel
    private let closeButtonModel = NarrationCloseButtonModel()
    private let panel: NarrationCapsuleFloatingPanel
    private let closeButtonPanel: NarrationCapsuleFloatingPanel

    private var machine: NarrationCapsuleStateMachine
    private var cancellables = Set<AnyCancellable>()
    private var scheduleTask: Task<Void, Never>? = nil
    private var hoverLeaveGraceTask: Task<Void, Never>? = nil
    private var globalMouseMonitor: Any? = nil
    private var localMouseMonitor: Any? = nil

    private var isHostShown: Bool = false
    private var lastObservedProseText: String = ""
    private var lastObservedRevision: UInt64 = 0
    private var lastObservedInterruptNonce: UInt64 = 0
    private var measuredPillSize: CGSize = CGSize(width: 180, height: 40)

    /// Grace window (~200ms) after pointer leaves both the pill rect and close-button panel
    /// before hiding the tiny close button and resuming the state machine's `0.8s` exit grace.
    internal var hoverLeaveGraceNanoseconds: UInt64 = 200_000_000

    /// Test-only override resolving `visibleFrame` for a given `activeCapturedDisplayID`
    /// so multi-display narration relocation can be verified deterministically on single-display hosts.
    internal var visibleFrameOverrideForTesting: ((CGDirectDisplayID) -> CGRect?)? = nil

    /// Test-only override for current AppKit pointer location used during hover leave re-checks.
    internal var currentMouseLocationForTesting: (() -> CGPoint)? = nil

    internal var panelFrameForTesting: CGRect { panel.frame }
    internal var mainPanelForTesting: NSPanel { panel }
    internal var panelIgnoresMouseEventsForTesting: Bool { panel.ignoresMouseEvents }
    internal var closeButtonPanelFrameForTesting: CGRect { closeButtonPanel.frame }
    internal var closeButtonPanelForTesting: NSPanel { closeButtonPanel }
    internal var closeButtonPanelIgnoresMouseEventsForTesting: Bool { closeButtonPanel.ignoresMouseEvents }
    internal var isCloseButtonVisibleForTesting: Bool { closeButtonPanel.isVisible }
    internal var isHoverMonitorActiveForTesting: Bool { globalMouseMonitor != nil || localMouseMonitor != nil }
    internal var isHoveringForTesting: Bool { machine.isHovering }
    internal var activeExitKindForTesting: NarrationExitKind? { machine.activeExit?.kind }
    internal var isCapsuleVisibleForTesting: Bool { machine.isVisible }
    internal var usesLightPillForTesting: Bool { viewModel.usesLightPill }
    internal var closeButtonUsesLightPillForTesting: Bool { closeButtonModel.usesLightPill }

    internal func currentPillScreenRectForTesting() -> CGRect {
        NarrationCapsuleLayout.pillScreenRect(
            panelFrame: panel.frame,
            pillSize: measuredPillSize,
            visibleFrame: activeVisibleFrame()
        )
    }

    internal func evaluateHoverForTesting(at appKitPoint: CGPoint, now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        evaluateHover(at: appKitPoint, now: now)
    }

    internal func triggerManualCloseForTesting() {
        handleManualClose()
    }

    public init(state: AppState, policy: NarrationAutoDismissPolicy = .default) {
        self.state = state
        self.policy = policy
        self.machine = NarrationCapsuleStateMachine(policy: policy)
        self.viewModel = NarrationCapsuleViewModel(policy: policy)

        // 1. Main narration panel — PERMANENTLY click-through (`ignoresMouseEvents = true`).
        let initialRect = NSRect(x: 0, y: 0, width: 260, height: 80)
        let panel = NarrationCapsuleFloatingPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configurePanel(
            panel,
            level: resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue)),
            ignoresMouseEvents: true
        )
        self.panel = panel

        // 2. Tiny 24×24pt interactive close-button panel (shown only while hovering the pill).
        let closePanel = NarrationCapsuleFloatingPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: NarrationCapsuleLayout.closeButtonSize,
                height: NarrationCapsuleLayout.closeButtonSize
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configurePanel(
            closePanel,
            level: resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)),
            ignoresMouseEvents: false
        )
        self.closeButtonPanel = closePanel

        let rootView = NarrationCapsuleRootView(
            model: viewModel,
            onMeasuredPillSize: { [weak self] size in
                self?.handleMeasuredPillSize(size)
            }
        )
        Self.attach(hostingView: NSHostingView(rootView: rootView), to: panel)

        let closeView = NarrationCloseButtonView(
            model: closeButtonModel,
            onHoverChanged: { [weak self] hovering in
                self?.handleCloseButtonHover(hovering)
            },
            onManualClose: { [weak self] in
                self?.handleManualClose()
            }
        )
        Self.attach(hostingView: NSHostingView(rootView: closeView), to: closePanel)
        SkydiveOwnWindowRegistry.shared.setWindowNumbers([closePanel.windowNumber], for: ObjectIdentifier(self))

        bindState()
    }

    deinit {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        scheduleTask?.cancel()
        hoverLeaveGraceTask?.cancel()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        let mainPanelRef = panel
        let closePanelRef = closeButtonPanel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                mainPanelRef.orderOut(nil)
                closePanelRef.orderOut(nil)
            }
        }
    }

    private static func configurePanel(
        _ panel: NSPanel,
        level: NSWindow.Level,
        ignoresMouseEvents: Bool
    ) {
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.isMovableByWindowBackground = false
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

    public func show() {
        isHostShown = true
        applyOverlaySharingType(to: panel)
        applyOverlaySharingType(to: closeButtonPanel)
        SkydiveOwnWindowRegistry.shared.setWindowNumbers([closeButtonPanel.windowNumber], for: ObjectIdentifier(self))
        syncFromAppState()
    }

    public func hide() {
        isHostShown = false
        scheduleTask?.cancel()
        scheduleTask = nil
        stopHoverMonitor()
        hideCloseButtonPanelImmediately()
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    public func alignToActiveScreen(animated: Bool = false) {
        updatePanelFrame(animated: animated)
        if closeButtonPanel.isVisible {
            repositionCloseButtonPanel()
        }
    }

    // MARK: - Reactive State Binding

    private func bindState() {
        Publishers.MergeMany(
            state.$streamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$isStreamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswerIsProse.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswerRevision.map { _ in () }.eraseToAnyPublisher(),
            state.$narrationUsesLightPill.map { _ in () }.eraseToAnyPublisher(),
            state.$currentTurnHasFormalVisualAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$phase.map { _ in () }.eraseToAnyPublisher(),
            state.$narrationInterruptEvent.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncFromAppState()
            }
        }
        .store(in: &cancellables)

        state.$activeCapturedDisplayID
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleActiveDisplayChanged()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleActiveDisplayChanged()
                }
            }
            .store(in: &cancellables)
    }

    private func handleActiveDisplayChanged() {
        hideCloseButtonPanelImmediately()
        if machine.isHovering {
            machine.setHovering(false, now: Date().timeIntervalSinceReferenceDate)
        }
        syncPanelAndTimer()
    }

    private func syncFromAppState() {
        let now = Date().timeIntervalSinceReferenceDate
        let isTurnContinuing = (state.phase == .thinking || state.phase == .working)
        let hasFormalVisualAnswer = state.currentTurnHasFormalVisualAnswer

        // 1. Process explicit active interrupt events first (new voice turn, new task, double-Esc, clear)
        if let interrupt = state.narrationInterruptEvent, interrupt.nonce > lastObservedInterruptNonce {
            lastObservedInterruptNonce = interrupt.nonce
            lastObservedProseText = ""
            machine.triggerActiveInterrupt(interrupt.reason, now: now)
        }

        // 2. Process prose narration updates from `AppState.streamingAnswer`
        let trimmed = state.streamingAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.streamingAnswerIsProse && !trimmed.isEmpty {
            let hasNewRevision = state.streamingAnswerRevision > lastObservedRevision
            let hasNewDirectText = (state.streamingAnswerRevision == 0) && (trimmed != lastObservedProseText)
            if hasNewRevision || hasNewDirectText {
                lastObservedRevision = state.streamingAnswerRevision
                lastObservedProseText = trimmed
                measuredPillSize = estimatePillSize(for: trimmed)
                machine.receiveNarration(
                    trimmed,
                    isStreaming: state.isStreamingAnswer,
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing,
                    now: now
                )
            } else if !state.isStreamingAnswer {
                machine.completeStream(
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing,
                    now: now
                )
            } else {
                machine.updateTurnContext(
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing,
                    now: now
                )
            }
        } else {
            if !state.isStreamingAnswer {
                machine.completeStream(
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing,
                    now: now
                )
            } else {
                machine.updateTurnContext(
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing,
                    now: now
                )
            }
        }

        syncPanelAndTimer()
    }

    // MARK: - Lightweight Hover Monitor & Tiny 24×24 Close-Button Panel

    private func syncHoverMonitor() {
        let shouldMonitor = isHostShown && machine.isVisible && machine.activeExit == nil
        if shouldMonitor {
            startHoverMonitorIfNeeded()
        } else {
            stopHoverMonitor()
            hideCloseButtonPanelImmediately()
        }
    }

    private func startHoverMonitorIfNeeded() {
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

    private func stopHoverMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func currentAppKitMouseLocation() -> CGPoint {
        currentMouseLocationForTesting?() ?? NSEvent.mouseLocation
    }

    private func evaluateHoverAtCurrentCursor() {
        evaluateHover(at: currentAppKitMouseLocation(), now: Date().timeIntervalSinceReferenceDate)
    }

    private func evaluateHover(at appKitPoint: CGPoint, now: TimeInterval) {
        guard isHostShown, machine.isVisible, machine.activeExit == nil else {
            stopHoverMonitor()
            hideCloseButtonPanelImmediately()
            return
        }

        let visible = activeVisibleFrame()
        let pillRect = NarrationCapsuleLayout.pillScreenRect(
            panelFrame: panel.frame,
            pillSize: measuredPillSize,
            visibleFrame: visible
        )
        let closeFrame = NarrationCapsuleLayout.closeButtonFrame(
            forPillRect: pillRect,
            visibleFrame: visible
        )
        let isHovering = closeButtonModel.isHoveringButton
            || NarrationCapsuleLayout.isPointerHovering(
                appKitPoint: appKitPoint,
                pillRect: pillRect,
                closeButtonFrame: closeFrame,
                isCloseButtonVisible: closeButtonPanel.isVisible
            )

        if isHovering {
            hoverLeaveGraceTask?.cancel()
            hoverLeaveGraceTask = nil
            showCloseButtonPanel(at: closeFrame)
            if !machine.isHovering {
                machine.setHovering(true, now: now)
                syncPanelAndTimer()
            }
        } else if machine.isHovering || closeButtonPanel.isVisible {
            scheduleHoverLeaveGrace()
        }
    }

    private func handleCloseButtonHover(_ hovering: Bool) {
        closeButtonModel.isHoveringButton = hovering
        if hovering {
            hoverLeaveGraceTask?.cancel()
            hoverLeaveGraceTask = nil
            if isHostShown && machine.isVisible && machine.activeExit == nil && !machine.isHovering {
                machine.setHovering(true, now: Date().timeIntervalSinceReferenceDate)
                syncPanelAndTimer()
            }
        } else {
            evaluateHoverAtCurrentCursor()
        }
    }

    private func syncOwnAuxiliaryWindow() {
        let rectCG: CGRect? = closeButtonPanel.isVisible ? appKitRectToCG(closeButtonPanel.frame) : nil
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: closeButtonPanel.windowNumber, screenRectCG: rectCG)],
            for: ObjectIdentifier(self)
        )
    }

    private func showCloseButtonPanel(at frame: CGRect) {
        if closeButtonPanel.frame != frame {
            closeButtonPanel.setFrame(frame, display: true)
        }
        if !closeButtonPanel.isVisible {
            closeButtonPanel.alphaValue = 0.0
            applyOverlaySharingType(to: closeButtonPanel)
            orderOverlayPanelFront(closeButtonPanel)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                closeButtonPanel.animator().alphaValue = 1.0
            }
        } else if closeButtonPanel.alphaValue < 0.99 {
            closeButtonPanel.alphaValue = 1.0
        }
        syncOwnAuxiliaryWindow()
    }

    private func repositionCloseButtonPanel() {
        let visible = activeVisibleFrame()
        let pillRect = NarrationCapsuleLayout.pillScreenRect(
            panelFrame: panel.frame,
            pillSize: measuredPillSize,
            visibleFrame: visible
        )
        let closeFrame = NarrationCapsuleLayout.closeButtonFrame(
            forPillRect: pillRect,
            visibleFrame: visible
        )
        if closeButtonPanel.frame != closeFrame {
            closeButtonPanel.setFrame(closeFrame, display: true)
        }
        syncOwnAuxiliaryWindow()
    }

    private func scheduleHoverLeaveGrace() {
        guard hoverLeaveGraceTask == nil else { return }
        let graceNs = hoverLeaveGraceNanoseconds
        hoverLeaveGraceTask = Task { @MainActor [weak self] in
            if graceNs > 0 {
                try? await Task.sleep(nanoseconds: graceNs)
            }
            guard let self, !Task.isCancelled else { return }
            self.hoverLeaveGraceTask = nil
            guard !self.closeButtonModel.isHoveringButton else { return }

            let visible = self.activeVisibleFrame()
            let pillRect = NarrationCapsuleLayout.pillScreenRect(
                panelFrame: self.panel.frame,
                pillSize: self.measuredPillSize,
                visibleFrame: visible
            )
            let closeFrame = NarrationCapsuleLayout.closeButtonFrame(
                forPillRect: pillRect,
                visibleFrame: visible
            )
            let stillInside = NarrationCapsuleLayout.isPointerHovering(
                appKitPoint: self.currentAppKitMouseLocation(),
                pillRect: pillRect,
                closeButtonFrame: closeFrame,
                isCloseButtonVisible: self.closeButtonPanel.isVisible
            )
            guard !stillInside else { return }

            self.hideCloseButtonPanelImmediately()
            if self.machine.isHovering {
                self.machine.setHovering(false, now: Date().timeIntervalSinceReferenceDate)
                self.syncPanelAndTimer()
            }
        }
    }

    private func hideCloseButtonPanelImmediately() {
        hoverLeaveGraceTask?.cancel()
        hoverLeaveGraceTask = nil
        closeButtonModel.isHoveringButton = false
        if closeButtonPanel.isVisible {
            closeButtonPanel.orderOut(nil)
            closeButtonPanel.alphaValue = 1.0
        }
        syncOwnAuxiliaryWindow()
    }

    private func handleManualClose() {
        stopHoverMonitor()
        hideCloseButtonPanelImmediately()
        let now = Date().timeIntervalSinceReferenceDate
        machine.triggerActiveInterrupt(.manualClose, now: now)
        syncPanelAndTimer()
    }

    private func handleMeasuredPillSize(_ size: CGSize) {
        let dw = abs(size.width - measuredPillSize.width)
        let dh = abs(size.height - measuredPillSize.height)
        guard dw > 1.0 || dh > 1.0 else { return }
        measuredPillSize = size
        if machine.isVisible {
            updatePanelFrame(animated: false)
            if closeButtonPanel.isVisible {
                repositionCloseButtonPanel()
            }
        }
    }

    private func syncPanelAndTimer() {
        let visibleFrame = activeVisibleFrame()
        let maxTextW = NarrationCapsuleLayout.maxTextWidth(forVisibleWidth: visibleFrame.width)
        let usesLightPill = state.narrationUsesLightPill
        viewModel.apply(machine: machine, maxTextWidth: maxTextW, usesLightPill: usesLightPill)
        if closeButtonModel.usesLightPill != usesLightPill {
            closeButtonModel.usesLightPill = usesLightPill
        }

        // Main narration panel MUST remain permanently click-through.
        if !panel.ignoresMouseEvents {
            panel.ignoresMouseEvents = true
        }

        if isHostShown && machine.isVisible {
            updatePanelFrame(animated: false)
            if !panel.isVisible {
                applyOverlaySharingType(to: panel)
                orderOverlayPanelFront(panel)
            }
            if closeButtonPanel.isVisible {
                repositionCloseButtonPanel()
            }
        } else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }

        syncHoverMonitor()
        rescheduleDeadlineTimer()
    }

    private func rescheduleDeadlineTimer() {
        scheduleTask?.cancel()
        scheduleTask = nil

        guard let deadline = machine.nextScheduledDeadline else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let delay = max(0.0, deadline - now)
        let delayNs = UInt64((delay * 1_000_000_000.0).rounded(.up))

        scheduleTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard let self, !Task.isCancelled else { return }
            let fireTime = max(deadline, Date().timeIntervalSinceReferenceDate)
            self.machine.advance(to: fireTime)
            self.syncPanelAndTimer()
        }
    }

    private func activeVisibleFrame() -> CGRect {
        if let override = visibleFrameOverrideForTesting?(state.activeCapturedDisplayID) {
            return override
        }
        if state.activeCapturedDisplayID != 0,
           let capturedScreen = ActiveDisplayResolver.screen(forDisplayID: state.activeCapturedDisplayID) {
            return capturedScreen.visibleFrame
        }
        return ActiveDisplayResolver.currentActiveScreen()?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1512, height: 940)
    }

    private func estimatePillSize(for text: String) -> CGSize {
        let visible = activeVisibleFrame()
        let maxTextW = NarrationCapsuleLayout.maxTextWidth(forVisibleWidth: visible.width)
        let metrics = InkTextPrefixMetrics.measure(
            text: text,
            fontSize: NarrationCapsuleLayout.fontSize,
            fontName: nil,
            weight: .regular,
            maxTextWidth: maxTextW
        )
        return CGSize(
            width: metrics.fullTextSize.width + NarrationCapsuleLayout.horizontalPadding * 2.0,
            height: metrics.fullTextSize.height + NarrationCapsuleLayout.verticalPadding * 2.0
        )
    }

    private func updatePanelFrame(animated: Bool) {
        let visible = activeVisibleFrame()
        let frame = NarrationCapsuleLayout.panelFrame(
            pillSize: measuredPillSize,
            visibleFrame: visible
        )
        if panel.frame != frame {
            panel.setFrame(frame, display: true, animate: animated)
        }
    }
}
