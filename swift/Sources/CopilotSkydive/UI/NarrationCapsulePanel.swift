import AppKit
import Combine
import SwiftUI

/// Non-activating borderless transparent floating panel for the Bottom Narration Capsule.
/// Never steals keyboard focus from the active macOS app or Composer HUD.
private final class NarrationCapsuleFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Pure, unit-testable layout metrics for the Bottom Narration Capsule panel.
public enum NarrationCapsuleLayout {
    public static let fontSize: CGFloat = 20.0
    public static let horizontalPadding: CGFloat = 16.0
    public static let verticalPadding: CGFloat = 7.0
    public static let bottomOffsetAboveVisibleFrame: CGFloat = 68.0
    public static let maxWidthCap: CGFloat = 680.0
    public static let horizontalScreenInset: CGFloat = 160.0

    /// Asymmetric transparent padding around the settled pill inside the `NSPanel`:
    /// - Leading/top/bottom accommodate drop shadow, `4pt` natural-exit blur, and the top-right hover `×`.
    /// - Trailing (`56pt`) accommodates the detached liquid-metaball solid black circle `⚫` (~26–36pt overhang) without clipping.
    public static let leadingPad: CGFloat = 18.0
    public static let topPad: CGFloat = 18.0
    public static let bottomPad: CGFloat = 18.0
    public static let trailingOverhangPad: CGFloat = 56.0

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
}

@MainActor
private final class NarrationCapsuleViewModel: ObservableObject {
    @Published var text: String = ""
    @Published var isVisible: Bool = false
    @Published var generation: UInt64 = 0
    @Published var isHovering: Bool = false
    @Published var activeExitKind: NarrationExitKind? = nil
    @Published var activeExitStartTime: TimeInterval? = nil
    @Published var maxTextWidth: CGFloat = 648.0
    let policy: NarrationAutoDismissPolicy

    init(policy: NarrationAutoDismissPolicy) {
        self.policy = policy
    }

    func apply(machine: NarrationCapsuleStateMachine, maxTextWidth: CGFloat) {
        let nextText = machine.visibleText ?? ""
        if text != nextText { text = nextText }
        if isVisible != machine.isVisible { isVisible = machine.isVisible }
        if generation != machine.generation { generation = machine.generation }
        if isHovering != machine.isHovering { isHovering = machine.isHovering }

        let nextKind = machine.activeExit?.kind
        let nextStart = machine.activeExit?.startedAt
        if activeExitKind != nextKind { activeExitKind = nextKind }
        if activeExitStartTime != nextStart { activeExitStartTime = nextStart }

        if abs(self.maxTextWidth - maxTextWidth) > 0.5 {
            self.maxTextWidth = maxTextWidth
        }
    }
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

private struct NarrationCapsuleRootView: View {
    @ObservedObject var model: NarrationCapsuleViewModel
    let onHoverChanged: (Bool) -> Void
    let onManualClose: () -> Void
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

                    ZStack(alignment: .topTrailing) {
                        InkTextPillAnimatedView(
                            text: model.text,
                            font: .system(size: NarrationCapsuleLayout.fontSize, weight: .regular, design: .default),
                            nsFontWeight: .regular,
                            fontSize: NarrationCapsuleLayout.fontSize,
                            fontName: nil,
                            textColor: .white,
                            pillFillColor: .black,
                            dotHoleColor: .white,
                            isTransparentBG: false,
                            maxTextWidth: model.maxTextWidth,
                            horizontalPadding: NarrationCapsuleLayout.horizontalPadding,
                            verticalPadding: NarrationCapsuleLayout.verticalPadding,
                            multilineAlignment: .center,
                            wipeExitStartTime: wipeExitStartTime,
                            timing: model.policy.inkTiming
                        )
                        .id(model.generation)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: NarrationPillSizeKey.self, value: proxy.size)
                            }
                        )

                        if model.isHovering && model.activeExitKind == nil {
                            Button(action: onManualClose) {
                                ZStack {
                                    Circle()
                                        .fill(Color.black.opacity(0.84))
                                    Circle()
                                        .strokeBorder(Color.white.opacity(0.30), lineWidth: 0.75)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(Color.white.opacity(0.92))
                                }
                                .frame(width: 20, height: 20)
                                .shadow(color: Color.black.opacity(0.30), radius: 4, x: 0, y: 1.5)
                            }
                            .buttonStyle(.plain)
                            .help("关闭播报")
                            .offset(x: 8, y: -8)
                            .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.12), value: model.isHovering)
                    .contentShape(Rectangle().inset(by: -10))
                    .onHover { hovering in
                        onHoverChanged(hovering)
                    }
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

/// Manages the bottom-center floating narration capsule `NSPanel` for `AppState.streamingAnswer`.
/// Owned by `DesktopCanvasPanelController` so it shares the overlay lifecycle and active-screen tracking
/// without modifying `main.swift` or `ComposerPanel.swift`.
@MainActor
public final class NarrationCapsulePanelController {
    private let state: AppState
    private let policy: NarrationAutoDismissPolicy
    private let viewModel: NarrationCapsuleViewModel
    private let panel: NarrationCapsuleFloatingPanel

    private var machine: NarrationCapsuleStateMachine
    private var cancellables = Set<AnyCancellable>()
    private var scheduleTask: Task<Void, Never>? = nil

    private var isHostShown: Bool = false
    private var lastObservedProseText: String = ""
    private var lastObservedRevision: UInt64 = 0
    private var lastObservedInterruptNonce: UInt64 = 0
    private var measuredPillSize: CGSize = CGSize(width: 180, height: 40)

    public init(state: AppState, policy: NarrationAutoDismissPolicy = .default) {
        self.state = state
        self.policy = policy
        self.machine = NarrationCapsuleStateMachine(policy: policy)
        self.viewModel = NarrationCapsuleViewModel(policy: policy)

        let initialRect = NSRect(x: 0, y: 0, width: 260, height: 80)
        let panel = NarrationCapsuleFloatingPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        applyOverlaySharingType(to: panel)
        self.panel = panel

        let rootView = NarrationCapsuleRootView(
            model: viewModel,
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            },
            onManualClose: { [weak self] in
                self?.handleManualClose()
            },
            onMeasuredPillSize: { [weak self] size in
                self?.handleMeasuredPillSize(size)
            }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        bindState()
    }

    deinit {
        scheduleTask?.cancel()
    }

    public func show() {
        isHostShown = true
        applyOverlaySharingType(to: panel)
        syncFromAppState()
    }

    public func hide() {
        isHostShown = false
        scheduleTask?.cancel()
        scheduleTask = nil
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    public func alignToActiveScreen(animated: Bool = false) {
        updatePanelFrame(animated: animated)
    }

    // MARK: - Reactive State Binding

    private func bindState() {
        Publishers.MergeMany(
            state.$streamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$isStreamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswerIsProse.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswerRevision.map { _ in () }.eraseToAnyPublisher(),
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

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updatePanelFrame(animated: false)
                }
            }
            .store(in: &cancellables)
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

    private func handleHoverChanged(_ hovering: Bool) {
        guard machine.isVisible, machine.activeExit == nil else { return }
        let now = Date().timeIntervalSinceReferenceDate
        machine.setHovering(hovering, now: now)
        syncPanelAndTimer()
    }

    private func handleManualClose() {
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
        }
    }

    private func syncPanelAndTimer() {
        let visibleFrame = activeVisibleFrame()
        let maxTextW = NarrationCapsuleLayout.maxTextWidth(forVisibleWidth: visibleFrame.width)
        viewModel.apply(machine: machine, maxTextWidth: maxTextW)

        if isHostShown && machine.isVisible {
            panel.ignoresMouseEvents = (machine.activeExit != nil)
            updatePanelFrame(animated: false)
            if !panel.isVisible {
                applyOverlaySharingType(to: panel)
                panel.orderFrontRegardless()
            }
        } else {
            panel.ignoresMouseEvents = true
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }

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
        ActiveDisplayResolver.currentActiveScreen()?.visibleFrame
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
