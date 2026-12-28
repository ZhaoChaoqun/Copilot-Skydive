import AppKit
import Combine
import QuartzCore
import SwiftUI
import simd

/// Borderless floating panel that can accept keyboard focus ONLY when inline text composing is active,
/// remaining strictly non-activating and non-key across Idle, Listening, Muted, and Working states.
private final class FloatingKeyPanel: NSPanel {
    var onEscape: (() -> Void)?
    var allowsKeyFocus: Bool = false

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Allow transparent top padding (`padTop`) to overlap the menu bar band up to `screen.frame.maxY`
        // so `orderFrontRegardless()` preserves `anchorTopCenter.y` without a 12pt vertical shift.
        guard let targetScreen = screen ?? self.screen ?? NSScreen.main else {
            return frameRect
        }
        var adjusted = frameRect
        if adjusted.maxY > targetScreen.frame.maxY {
            adjusted.origin.y = targetScreen.frame.maxY - adjusted.height
        }
        return adjusted
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Permanently click-through, non-activating companion panel for the minimalist Liquid Glass
/// status pill (`Listening` / `Muted` / concise real task phrase) anchored beneath the 6-petal Blossom.
/// Surrounding transparent shadow padding and text label remain 100% click-through at WindowServer level.
private final class BlossomStatusPillFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Tight, zero-padding interactive companion panel hosting ONLY the visible circular Stop (and Unmute
/// when Muted) buttons aligned pixel-for-pixel inside the trailing slot of `BlossomStatusPillFloatingPanel`.
private final class BlossomStatusControlsFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Custom `NSHostingView` enforcing strict circular hit-testing inside `BlossomStatusControlsFloatingPanel`
/// so only the visible Stop / Unmute button circles ever receive pointer clicks.
@MainActor
private final class InteractiveControlHitTestHostingView<Content: View>: NSHostingView<Content> {
    var currentMetrics: BlossomStatusPillLayout.Metrics?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let metrics = currentMetrics else { return nil }
        let localPoint = convert(point, from: superview)
        guard BlossomStatusPillLayout.isPointInInteractiveControl(localPoint, metrics: metrics) else {
            return nil
        }
        return super.hitTest(point)
    }
}

/// Bridges imperative focus triggers, one-shot submitted-text ink dissolve snapshots,
/// active transition envelopes, and hidden-panel dormancy from AppKit (`ComposerPanelController`)
/// into SwiftUI without polluting top-level `AppState`.
@MainActor
private final class ComposerFocusCoordinator: ObservableObject {
    @Published var focusTick: UInt64 = 0
    @Published var submittedInkSnapshot: SubmittedInkSnapshot? = nil
    @Published var activeTransitionEnvelope: ComposerTransitionEnvelope? = nil
    @Published var isPanelHidden: Bool = false
    private(set) var lastFocusRequestAt: CFAbsoluteTime = 0

    func requestFocus() {
        lastFocusRequestAt = CFAbsoluteTimeGetCurrent()
        focusTick &+= 1
    }

    func triggerSubmittedInk(_ snapshot: SubmittedInkSnapshot) {
        submittedInkSnapshot = snapshot
    }

    func clearSubmittedInk(id: UUID) {
        if submittedInkSnapshot?.id == id {
            submittedInkSnapshot = nil
        }
    }
}

/// Shared leaf observable synchronizing presentation and measured layout metrics across the
/// click-through glass pill panel and the tight interactive controls panel.
@MainActor
private final class BlossomStatusPillCoordinator: ObservableObject {
    @Published private(set) var presentation: BlossomStatusPillPresentation
    @Published private(set) var metrics: BlossomStatusPillLayout.Metrics

    init() {
        let initial = BlossomStatusPillPresentation(
            mode: .hidden,
            label: "",
            showsUnmuteButton: false,
            showsStopButton: false,
            unmuteHelpText: nil,
            stopHelpText: ""
        )
        self.presentation = initial
        self.metrics = BlossomStatusPillLayout.measure(for: initial)
    }

    func update(
        presentation: BlossomStatusPillPresentation,
        metrics: BlossomStatusPillLayout.Metrics
    ) {
        if self.presentation != presentation {
            self.presentation = presentation
        }
        if self.metrics != metrics {
            self.metrics = metrics
        }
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

/// Dedicated leaf observable isolating high-frequency drag/pull shoulder flex updates strictly
/// to `MeteredBlossomSurfaceView` and `ElasticCapsuleGlassBackdrop` (zero top-level `AppState` fanout).
@MainActor
internal final class HUDFlexCoordinator: ObservableObject {
    @Published private(set) var targetFlex: BlossomFlexState = .zero

    private var smoothedVelocity: SIMD2<Double> = .zero
    private var idleRelaxTask: Task<Void, Never>?

    private static let velocityScale: Double = 1150.0
    private static let smoothingAlpha: Double = 0.42
    private static let idleRelaxDelayNs: UInt64 = 90_000_000

    func updatePullOffset(
        _ offset: CGVector,
        pullPoint: SIMD2<Double>,
        reduceMotion: Bool
    ) {
        if reduceMotion {
            reset()
            return
        }
        idleRelaxTask?.cancel()
        idleRelaxTask = nil

        let rawX = tanh(Double(offset.dx) / 18.0) * 0.28
        let rawY = tanh(Double(offset.dy) / 18.0) * 0.28
        let next = BlossomFlexState(
            pullPoint: pullPoint,
            pullDisplacement: SIMD2(rawX, rawY)
        )
        if targetFlex != next {
            targetFlex = next
        }
    }

    func updateDragVelocity(
        delta: CGVector,
        pullPoint: SIMD2<Double>,
        dt: Double,
        reduceMotion: Bool
    ) {
        if reduceMotion {
            reset()
            return
        }
        let clampedDt = min(0.05, max(1.0 / 240.0, dt.isFinite ? dt : (1.0 / 60.0)))
        let inst = SIMD2(Double(delta.dx) / clampedDt, Double(delta.dy) / clampedDt)
        smoothedVelocity += (inst - smoothedVelocity) * Self.smoothingAlpha

        let dispX = tanh(smoothedVelocity.x / Self.velocityScale)
        let dispY = tanh(smoothedVelocity.y / Self.velocityScale)
        let next = BlossomFlexState(
            pullPoint: pullPoint,
            pullDisplacement: SIMD2(dispX, dispY)
        )
        if targetFlex != next {
            targetFlex = next
        }
        scheduleIdleRelax()
    }

    func endDrag(reduceMotion: Bool) {
        idleRelaxTask?.cancel()
        idleRelaxTask = nil
        smoothedVelocity = .zero
        if targetFlex != .zero {
            targetFlex = .zero
        }
        if reduceMotion {
            reset()
        }
    }

    func reset() {
        idleRelaxTask?.cancel()
        idleRelaxTask = nil
        smoothedVelocity = .zero
        if targetFlex != .zero {
            targetFlex = .zero
        }
    }

    private func scheduleIdleRelax() {
        idleRelaxTask?.cancel()
        idleRelaxTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleRelaxDelayNs)
            guard let self, !Task.isCancelled else { return }
            self.smoothedVelocity = .zero
            if self.targetFlex != .zero {
                self.targetFlex = .zero
            }
        }
    }
}

/// Bridges drag gestures from SwiftUI into `ComposerPanelController` without retain cycles.
@MainActor
private final class HUDDragBridge {
    var originProvider: (() -> CGPoint)?
    var onDragOrigin: ((CGPoint) -> Void)?
    var onPullOffset: ((CGVector, SIMD2<Double>) -> Void)?
    var onDragFlex: ((CGVector, SIMD2<Double>, Double) -> Void)?
    var onDragEnd: (() -> Void)?
    var onFlexCancel: (() -> Void)?
}

// MARK: - Unified Liquid Glass Capsule <-> 6-Petal Blossom HUD Mode

public enum SkydiveHUDMode: Equatable, Sendable {
    /// State A: Compact Liquid Glass input capsule (`Control computer` + mic) when voice is off/idle (0 FPS).
    case idleCapsule
    /// State B: Focused multi-line auto-growing composer capsule (`308–384pt x 44..4 lines`) with 2.1pt focus ring (0 FPS).
    case composing
    /// State C: Floating 68pt 6-petal Metal Blossom in Listening (or frosted Muted) state.
    case listeningBlossom
    /// State D: Floating 68pt 6-petal Metal Blossom in Working/Thinking/Responding state.
    case workingBlossom

    /// Source-compatibility aliases for callers referencing the previous mode names.
    public static let listeningOrb: SkydiveHUDMode = .listeningBlossom
    public static let workingOrb: SkydiveHUDMode = .workingBlossom

    /// True ONLY when rendered as the 6-petal Blossom (`blossomProgress == 1.0`).
    public var isBlossomMode: Bool {
        switch self {
        case .listeningBlossom, .workingBlossom:
            return true
        case .idleCapsule, .composing:
            return false
        }
    }

    /// Continuous morph target (`0.0` = capsule, `1.0` = 6-petal Blossom).
    public var blossomProgress: CGFloat {
        isBlossomMode ? 1.0 : 0.0
    }

    public static func resolve(
        phase: AgentPhase,
        isVoiceActive: Bool,
        isTextComposing: Bool,
        hasDraft: Bool = false
    ) -> SkydiveHUDMode {
        // Preserved drafts intentionally do not trap the HUD in `.composing` once dismissed via `Esc`.
        _ = hasDraft
        if isTextComposing || phase == .composing {
            return .composing
        }
        switch phase {
        case .thinking, .working, .responding:
            return .workingBlossom
        case .listening, .muted, .idle:
            return isVoiceActive ? .listeningBlossom : .idleCapsule
        case .composing:
            return .composing
        }
    }

    @MainActor
    public static func resolve(for state: AppState) -> SkydiveHUDMode {
        resolve(
            phase: state.phase,
            isVoiceActive: state.isVoiceActive,
            isTextComposing: state.isTextComposing
        )
    }

    /// Returns `true` when the active 6-petal Blossom should render the calm frosted Muted state
    /// (voice active + muted while in `.listeningBlossom`, never while `.workingBlossom` or capsule modes).
    public static func isMutedBlossom(
        mode: SkydiveHUDMode,
        phase: AgentPhase,
        isMuted: Bool
    ) -> Bool {
        mode == .listeningBlossom && (isMuted || phase == .muted)
    }

    @MainActor
    public static func isMutedBlossom(for state: AppState) -> Bool {
        let mode = resolve(for: state)
        return isMutedBlossom(mode: mode, phase: state.phase, isMuted: state.isMuted)
    }
}

/// Symmetric per-axis maximum envelope locking both `NSPanel` and `BlossomSurfaceView` bounds
/// across any Capsule (`248–384 × 44+`) <-> 6-Petal Blossom (`68 × 68`) transition (and during
/// `SubmittedInkOverlay` dissolve) so neither axis shrinks early, `fitScale` stays `1.0`, and
/// submitted ink text renders at full caption width instead of being crushed to `8pt`.
public struct ComposerTransitionEnvelope: Equatable, Sendable {
    public let contentSize: CGSize
    public let panelSize: CGSize
    public let blossomViewportSize: CGSize

    public static func resolve(
        from previousContentSize: CGSize,
        to targetContentSize: CGSize,
        padX: CGFloat = ComposerPanelController.Metrics.padX,
        padTop: CGFloat = ComposerPanelController.Metrics.padTop,
        padBottom: CGFloat = ComposerPanelController.Metrics.padBottom
    ) -> ComposerTransitionEnvelope {
        let envW = max(previousContentSize.width, targetContentSize.width)
        let envH = max(previousContentSize.height, targetContentSize.height)
        let content = CGSize(width: envW, height: envH)
        let panel = CGSize(width: envW + padX * 2, height: envH + padTop + padBottom)
        let blossomViewport = CGSize(
            width: min(panel.width, envW + 24),
            height: min(panel.height, envH + 24)
        )
        return ComposerTransitionEnvelope(
            contentSize: content,
            panelSize: panel,
            blossomViewportSize: blossomViewport
        )
    }
}

/// Pure, unit-testable builder translating Composer HUD state into `BlossomSurfaceState`
/// while strictly enforcing TRUE 0 FPS in Idle, Composing, Muted, Silent, and Hidden states.
public enum ComposerBlossomStateBuilder {
    public static func resolve(
        mode: SkydiveHUDMode,
        isMuted: Bool,
        isHovering: Bool,
        isPressed: Bool,
        isVoiceDormant: Bool,
        isCapsuleDormant: Bool,
        isPanelHidden: Bool = false,
        capsuleSize: CGSize,
        blossomDiameter: CGFloat = ComposerPanelController.Metrics.orbCoreDiameter,
        voiceLevel: Float,
        reduceMotion: Bool,
        isDarkAppearance: Bool,
        flex: BlossomFlexState = .zero
    ) -> BlossomSurfaceState {
        let effectiveFlex = (reduceMotion || isPanelHidden) ? .zero : flex
        if isPanelHidden {
            return BlossomSurfaceState(
                blossomProgress: mode.blossomProgress,
                capsuleSize: capsuleSize,
                blossomDiameter: blossomDiameter,
                voiceLevel: 0.0,
                isVoiceActive: false,
                isWorking: false,
                isMuted: false,
                isHovering: false,
                isPressed: false,
                isDormant: true,
                reduceMotion: reduceMotion,
                isDarkAppearance: isDarkAppearance,
                flex: .zero
            )
        }
        switch mode {
        case .idleCapsule, .composing:
            // Negative-latch `isCapsuleDormant`: starts `true` on cold idle launch (0 FPS from frame 0),
            // flips to `false` while in Blossom so frame 0 of `Blossom -> Capsule` runs smoothly at 120fps
            // with zero snap, then re-arms to `true` once settled (~280ms) to guarantee TRUE 0 FPS.
            let dormant = reduceMotion || (isCapsuleDormant && effectiveFlex.isZero)
            return BlossomSurfaceState(
                blossomProgress: 0.0,
                capsuleSize: capsuleSize,
                blossomDiameter: blossomDiameter,
                voiceLevel: 0.0,
                isVoiceActive: false,
                isWorking: false,
                isMuted: false,
                isHovering: false,
                isPressed: false,
                isDormant: dormant,
                reduceMotion: reduceMotion,
                isDarkAppearance: isDarkAppearance,
                flex: effectiveFlex
            )

        case .listeningBlossom:
            // Silent or dormant listening stays visually vibrant cyan while pausing automatically at 0 FPS
            // whenever `voiceLevel <= BlossomAcousticEngine.noiseFloor` (0.004).
            let effectiveVoiceLevel: Float = (isMuted || (isVoiceDormant && voiceLevel <= BlossomAcousticEngine.noiseFloor))
                ? 0.0
                : voiceLevel
            return BlossomSurfaceState(
                blossomProgress: 1.0,
                capsuleSize: capsuleSize,
                blossomDiameter: blossomDiameter,
                voiceLevel: effectiveVoiceLevel,
                isVoiceActive: true,
                isWorking: false,
                isMuted: isMuted,
                isHovering: isHovering,
                isPressed: isPressed,
                isDormant: false,
                reduceMotion: reduceMotion,
                isDarkAppearance: isDarkAppearance,
                flex: effectiveFlex
            )

        case .workingBlossom:
            return BlossomSurfaceState(
                blossomProgress: 1.0,
                capsuleSize: capsuleSize,
                blossomDiameter: blossomDiameter,
                voiceLevel: isMuted ? 0.0 : voiceLevel,
                isVoiceActive: false,
                isWorking: true,
                isMuted: false,
                isHovering: isHovering,
                isPressed: isPressed,
                isDormant: false,
                reduceMotion: reduceMotion,
                isDarkAppearance: isDarkAppearance,
                flex: effectiveFlex
            )
        }
    }
}

// MARK: - ComposerPanelController (Top-Center Anchored Capsule <-> 6-Petal Blossom HUD)

@MainActor
public final class ComposerPanelController {
    private let state: AppState
    private let focusCoordinator = ComposerFocusCoordinator()
    private let hoverCoordinator = HUDHoverCoordinator()
    private let flexCoordinator = HUDFlexCoordinator()
    private let statusPillCoordinator = BlossomStatusPillCoordinator()
    private let flightController = ComposerFlightController()
    private let dragBridge = HUDDragBridge()
    private let panel: FloatingKeyPanel
    private let hostingView: NSHostingView<ComposerRootView>
    private let statusPillPanel: BlossomStatusPillFloatingPanel
    private let statusControlsPanel: BlossomStatusControlsFloatingPanel
    private let statusControlsHostingView: InteractiveControlHitTestHostingView<BlossomStatusControlsRootView>
    private var cancellables = Set<AnyCancellable>()
    private var hasPositionedOnce = false
    private var hasHiddenAtLeastOnce = false
    private var isAwaitingRevealFlight = false
    private var anchorTopCenter: NSPoint = .zero
    private var lastObservedPanelOrigin: CGPoint?
    private var lastObservedMoveTime: CFTimeInterval?
    private var isProgrammaticFrameChange = false
    private var programmaticAnimationCount = 0
    private var frameTransitionGeneration: UInt64 = 0
    private var lastTargetPanelFrame: NSRect?
    private var lastLayoutMode: SkydiveHUDMode
    private var lastTargetContentSize: CGSize
    private var liveComposingLayoutOverride: GrowingComposerLayout?
    private var reconcileTask: Task<Void, Never>?
    private var transitionEnvelopeTask: Task<Void, Never>?
    internal var reduceMotionProvider: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    internal static let transitionEnvelopeDurationNs: UInt64 = 290_000_000

    private struct DraftLayoutBucket: Equatable {
        let width: CGFloat
        let height: CGFloat
    }

    private struct PanelLayoutSnapshot: Equatable {
        let phase: AgentPhase
        let isVoiceActive: Bool
        let isTextComposing: Bool
        let composingWidth: CGFloat
        let composingHeight: CGFloat
        let hasError: Bool
    }

    private struct StatusPillStateSnapshot: Equatable {
        let phase: AgentPhase
        let isVoiceActive: Bool
        let isMuted: Bool
        let isTextComposing: Bool
        let hasError: Bool
        let hotkeyLabel: String
    }

    /// Unified Capsule <-> 6-Petal Blossom layout metrics with symmetric 24pt shadow/AA-skirt padding.
    public enum Metrics {
        public static let padX: CGFloat = 24
        public static let padTop: CGFloat = 24
        public static let padBottom: CGFloat = 24
        public static let topMenuBarGap: CGFloat = 12

        // State A: Idle compact capsule (`248 x 44pt`)
        public static let idleCapsuleWidth: CGFloat = 248
        public static let capsuleHeight: CGFloat = 44

        // State B: Multi-line auto-growing text composer (`308..384pt x 44..4 lines`)
        public static let composingMinWidth: CGFloat = GrowingComposerMetrics.defaultMinWidth
        public static let composingMaxWidth: CGFloat = GrowingComposerMetrics.defaultMaxWidth
        public static let composingMaxLines: Int = GrowingComposerMetrics.defaultMaxLines
        public static let composingChromeHorizontalInset: CGFloat = GrowingComposerMetrics.defaultChromeHorizontalInset

        // State C & D: `68pt` continuous 6-petal Metal Blossom
        public static let orbCoreDiameter: CGFloat = 68

        // Temporary downward error micro-pill (shown ONLY when `lastError` is non-empty)
        public static let auxStripSpacing: CGFloat = 6
        public static let auxStripHeight: CGFloat = 28
        public static let auxStripWidth: CGFloat = 288

        // Corner dismiss button sizes
        public static let capsuleCloseDiameter: CGFloat = 20
        public static let orbCloseDiameter: CGFloat = 18
    }

    internal var panelFrame: NSRect { panel.frame }
    internal var hostingViewFrame: NSRect { hostingView.frame }
    internal var currentAnchorTopCenter: NSPoint { anchorTopCenter }
    internal var hostingViewSizingOptions: NSHostingSizingOptions { hostingView.sizingOptions }
    internal var panelAppearanceName: NSAppearance.Name? { panel.appearance?.name }
    internal var panelAcceptsMouseMovedEvents: Bool { panel.acceptsMouseMovedEvents }
    internal var panelCanBecomeKey: Bool { panel.canBecomeKey }
    internal var isHoveringControls: Bool { hoverCoordinator.isHovering }
    internal var composerPanelForTesting: NSPanel { panel }
    internal var statusPillPanelForTesting: NSPanel { statusPillPanel }
    internal var statusControlsPanelForTesting: NSPanel { statusControlsPanel }
    internal var isStatusPillVisibleForTesting: Bool { statusPillPanel.isVisible }
    internal var isStatusControlsVisibleForTesting: Bool { statusControlsPanel.isVisible }
    internal var currentStatusPillPresentationForTesting: BlossomStatusPillPresentation {
        statusPillCoordinator.presentation
    }
    internal var currentStatusPillMetricsForTesting: BlossomStatusPillLayout.Metrics {
        statusPillCoordinator.metrics
    }
    internal var latestSubmittedInkSnapshotForTesting: SubmittedInkSnapshot? {
        focusCoordinator.submittedInkSnapshot
    }
    internal var activeTransitionEnvelopeForTesting: ComposerTransitionEnvelope? {
        focusCoordinator.activeTransitionEnvelope
    }
    internal var isBlossomDisplayLinkPausedForTesting: Bool {
        findBlossomHostView(in: hostingView)?.isDisplayLinkPaused ?? true
    }
    internal var capsuleGlassViewForTesting: NSView? {
        findView(withAccessibilityIdentifier: ElasticCapsuleGlassLayout.capsuleGlassAccessibilityID, in: hostingView)
    }
    internal var flightCarrierPanelForTesting: NSPanel { flightController.flightCarrierPanelForTesting }
    internal var flightControllerForTesting: ComposerFlightController { flightController }
    internal var flexCoordinatorForTesting: HUDFlexCoordinator { flexCoordinator }
    internal var panelAlphaValueForTesting: CGFloat { panel.alphaValue }
    internal var panelIgnoresMouseEventsForTesting: Bool { panel.ignoresMouseEvents }
    internal var isPanelHiddenForTesting: Bool { focusCoordinator.isPanelHidden }
    internal var isBackingPanelVisibleForTesting: Bool { panel.isVisible }
    internal var isAwaitingRevealFlightForTesting: Bool { isAwaitingRevealFlight }

    internal func hitTestStatusControlsForTesting(localPoint: CGPoint) -> NSView? {
        statusControlsHostingView.hitTest(localPoint)
    }

    internal func setHoveringForTesting(_ hovering: Bool) {
        hoverCoordinator.setHoveringImmediately(hovering)
        // Intentionally never alters panelSize — hover must keep NSPanel geometry 100% invariant.
    }

    internal func handleEscapeForTesting() {
        handleEscape()
    }

    internal func applyLiveComposingLayoutForTesting(_ layout: GrowingComposerLayout) {
        handleLiveComposingLayoutChange(layout)
    }

    /// Captures a live `@MainActor` UI & geometry snapshot for the opt-in QA `ui_snapshot` RPC.
    /// All rects (`composerRect`, `statusPillRect`, `errorPillRect`, `visibleFrame`) use
    /// CoreGraphics top-left display coordinates for direct overlap and containment auditing.
    public func qaUISnapshot() -> QAUISnapshot {
        let primaryHeight = NSScreen.screens.first?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        let composerVisible = panel.isVisible && !focusCoordinator.isPanelHidden
        let composerRectCG: CGRect? = composerVisible
            ? Self.visibleContentRectCG(panelFrame: panel.frame, primaryScreenHeight: primaryHeight)
            : nil

        let trimmedError = (state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hudMode = SkydiveHUDMode.resolve(for: state)
        let errorPillVisible = composerVisible && !trimmedError.isEmpty && hudMode != .composing
        let errorPillRect: QARectSnapshot? = {
            guard errorPillVisible, let comp = composerRectCG else { return nil }
            let errW = min(comp.width, Metrics.auxStripWidth - 8)
            let errH = Metrics.auxStripHeight
            let errX = comp.midX - errW * 0.5
            let errY = comp.maxY - errH
            return QARectSnapshot(CGRect(x: errX, y: errY, width: errW, height: errH))
        }()

        let statusPresentation = statusPillCoordinator.presentation
        let statusPillVisible = statusPillPanel.isVisible && statusPresentation.isVisible
        let statusPillRect: QARectSnapshot? = {
            guard statusPillVisible else { return nil }
            let visibleAppKit = BlossomStatusPillLayout.visiblePillFrame(
                in: statusPillPanel.frame,
                metrics: statusPillCoordinator.metrics
            )
            return QARectSnapshot(ActionGate.appKitRectToCG(visibleAppKit, primaryScreenHeight: primaryHeight))
        }()

        let visibleFrameCG: QARectSnapshot? = {
            guard let screen = panel.screen ?? ActiveDisplayResolver.currentActiveScreen() ?? NSScreen.screens.first else {
                return nil
            }
            return QARectSnapshot(ActionGate.appKitRectToCG(screen.visibleFrame, primaryScreenHeight: primaryHeight))
        }()

        let isDisplayLinkPaused = findBlossomHostView(in: hostingView)?.isDisplayLinkPaused ?? true

        var shapeCountsByKind: [String: Int] = [:]
        var shapeCountsByCanvas: [String: Int] = [:]
        for shape in state.drawnShapes {
            shapeCountsByKind[shape.kind.rawValue, default: 0] += 1
            let bucket = shape.canvasID ?? "desktop"
            shapeCountsByCanvas[bucket, default: 0] += 1
        }

        return QAUISnapshot(
            phase: state.phase.rawValue,
            isVoiceActive: state.isVoiceActive,
            isMuted: state.isMuted,
            isTextComposing: state.isTextComposing,
            lastError: state.lastError,
            blossomStatusMode: statusPresentation.mode.rawValue,
            blossomStatusLabel: statusPresentation.label,
            streamingAnswer: state.streamingAnswer,
            streamingAnswerIsProse: state.streamingAnswerIsProse,
            composerRect: composerRectCG.map(QARectSnapshot.init),
            statusPillRect: statusPillRect,
            errorPillRect: errorPillRect,
            errorPillVisible: errorPillVisible,
            statusPillVisible: statusPillVisible,
            statusStopButtonVisible: statusPresentation.showsStopButton && statusControlsPanel.isVisible,
            composerVisible: composerVisible,
            composerHoldsKeyFocus: panel.isKeyWindow && state.isTextComposing,
            visibleFrame: visibleFrameCG,
            desktopDrawingsCount: state.drawnShapes.count,
            floatingLabelsCount: state.floatingLabels.count,
            activeCanvasesCount: state.floatingCanvases.count,
            shapeCountsByKind: shapeCountsByKind,
            shapeCountsByCanvas: shapeCountsByCanvas,
            isDisplayLinkPaused: isDisplayLinkPaused
        )
    }

    public init(state: AppState) {
        self.state = state

        let initialSize = Self.panelSize(for: state, isHovering: false)
        self.lastLayoutMode = SkydiveHUDMode.resolve(for: state)
        self.lastTargetContentSize = CGSize(
            width: max(1, initialSize.width - Metrics.padX * 2),
            height: max(1, initialSize.height - Metrics.padTop - Metrics.padBottom)
        )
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
        panel.level = resolveOverlayWindowLevel(.floating)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        applyOverlaySharingType(to: panel)

        var beginComposingBridge: (() -> Void)? = nil
        var escapeComposingBridge: (() -> Void)? = nil
        var liveLayoutBridge: ((GrowingComposerLayout) -> Void)? = nil
        var flushLiveEditorBridge: (() -> String?)? = nil
        let rootView = ComposerRootView(
            state: state,
            focusCoordinator: focusCoordinator,
            hoverCoordinator: hoverCoordinator,
            flexCoordinator: flexCoordinator,
            dragBridge: dragBridge,
            onBeginComposing: { beginComposingBridge?() },
            onEscapeComposing: { escapeComposingBridge?() },
            onLiveComposingLayoutChange: { liveLayoutBridge?($0) },
            onFlushLiveEditorText: { flushLiveEditorBridge?() },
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

        // 1. Permanently click-through glass status pill panel beneath the 6-petal Blossom.
        let statusPillSize = BlossomStatusPillLayout.pillPanelSize()
        let statusPanel = BlossomStatusPillFloatingPanel(
            contentRect: NSRect(origin: .zero, size: statusPillSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        statusPanel.appearance = nil
        statusPanel.isOpaque = false
        statusPanel.backgroundColor = .clear
        statusPanel.hasShadow = false
        statusPanel.level = resolveOverlayWindowLevel(.floating)
        statusPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        statusPanel.ignoresMouseEvents = true
        statusPanel.acceptsMouseMovedEvents = false
        statusPanel.isMovableByWindowBackground = false
        statusPanel.hidesOnDeactivate = false
        statusPanel.isReleasedWhenClosed = false
        statusPanel.animationBehavior = .none
        applyOverlaySharingType(to: statusPanel)

        let statusHosting = NSHostingView(
            rootView: BlossomStatusPillRootView(coordinator: statusPillCoordinator)
        )
        statusHosting.sizingOptions = []
        statusHosting.wantsLayer = true
        statusHosting.layer?.backgroundColor = NSColor.clear.cgColor
        statusHosting.frame = NSRect(origin: .zero, size: statusPillSize)
        statusHosting.autoresizingMask = [.width, .height]
        statusPanel.contentView = statusHosting
        self.statusPillPanel = statusPanel

        // 2. Tight zero-padding interactive controls panel hosting ONLY Stop (and Unmute when Muted).
        let initialControlsSize = statusPillCoordinator.metrics.controlsSize
        let controlsPanel = BlossomStatusControlsFloatingPanel(
            contentRect: NSRect(origin: .zero, size: initialControlsSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        controlsPanel.appearance = nil
        controlsPanel.isOpaque = false
        controlsPanel.backgroundColor = .clear
        controlsPanel.hasShadow = false
        controlsPanel.level = resolveOverlayWindowLevel(.floating)
        controlsPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        controlsPanel.ignoresMouseEvents = false
        controlsPanel.acceptsMouseMovedEvents = true
        controlsPanel.isMovableByWindowBackground = false
        controlsPanel.hidesOnDeactivate = false
        controlsPanel.isReleasedWhenClosed = false
        controlsPanel.animationBehavior = .none
        applyOverlaySharingType(to: controlsPanel)

        let controlsHosting = InteractiveControlHitTestHostingView(
            rootView: BlossomStatusControlsRootView(
                coordinator: statusPillCoordinator,
                onUnmute: { [weak state] in
                    guard let state else { return }
                    NativeHUDInteraction.handleUnmuteButtonTap(state: state)
                },
                onStop: { [weak state] in
                    guard let state else { return }
                    NativeHUDInteraction.handleStopButtonTap(state: state)
                }
            )
        )
        controlsHosting.sizingOptions = []
        controlsHosting.wantsLayer = true
        controlsHosting.layer?.backgroundColor = NSColor.clear.cgColor
        controlsHosting.frame = NSRect(origin: .zero, size: initialControlsSize)
        controlsHosting.autoresizingMask = [.width, .height]
        controlsHosting.currentMetrics = statusPillCoordinator.metrics
        controlsPanel.contentView = controlsHosting
        self.statusControlsPanel = controlsPanel
        self.statusControlsHostingView = controlsHosting

        beginComposingBridge = { [weak self] in
            guard let self else { return }
            if let focus = self.state.onFocusText {
                focus()
            } else {
                self.focusTextInput()
            }
        }
        escapeComposingBridge = { [weak self] in
            self?.handleEscape()
        }
        liveLayoutBridge = { [weak self] layout in
            self?.handleLiveComposingLayoutChange(layout)
        }
        flushLiveEditorBridge = { [weak self] in
            self?.flushLiveComposerEditorText()
        }

        let previousSubmittedInk = state.onSubmittedInk
        state.onSubmittedInk = { [weak focusCoordinator] snapshot in
            focusCoordinator?.triggerSubmittedInk(snapshot)
            previousSubmittedInk?(snapshot)
        }
        state.isComposerHoldingKeyboardFocus = { [weak panel] in
            panel?.isKeyWindow ?? false
        }

        dragBridge.originProvider = { [weak self] in
            self?.panel.frame.origin ?? .zero
        }
        dragBridge.onDragOrigin = { [weak self] origin in
            self?.applyUserDragOrigin(origin)
        }
        dragBridge.onPullOffset = { [weak self] offset, pullPoint in
            guard let self else { return }
            self.flexCoordinator.updatePullOffset(
                offset,
                pullPoint: pullPoint,
                reduceMotion: self.reduceMotionProvider()
            )
        }
        dragBridge.onDragFlex = { [weak self] delta, pullPoint, dt in
            guard let self else { return }
            self.flexCoordinator.updateDragVelocity(
                delta: delta,
                pullPoint: pullPoint,
                dt: dt,
                reduceMotion: self.reduceMotionProvider()
            )
        }
        dragBridge.onDragEnd = { [weak self] in
            guard let self else { return }
            self.flexCoordinator.endDrag(reduceMotion: self.reduceMotionProvider())
            self.finalizeUserDrag()
        }
        dragBridge.onFlexCancel = { [weak self] in
            guard let self else { return }
            self.flexCoordinator.endDrag(reduceMotion: self.reduceMotionProvider())
        }

        panel.onEscape = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleEscape()
            }
        }

        bindState()
        centerAtTop()
        syncOwnAuxiliaryWindows()
    }

    deinit {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        reconcileTask?.cancel()
        transitionEnvelopeTask?.cancel()
        let mainPanelRef = panel
        let statusPanelRef = statusPillPanel
        let controlsPanelRef = statusControlsPanel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controlsPanelRef.orderOut(nil)
                statusPanelRef.orderOut(nil)
                mainPanelRef.orderOut(nil)
            }
        }
    }

    private func syncOwnAuxiliaryWindows() {
        let primaryHeight = NSScreen.screens.first?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        let mainRectCG: CGRect? = panel.isVisible
            ? Self.visibleContentRectCG(panelFrame: panel.frame, primaryScreenHeight: primaryHeight)
            : nil
        let controlsRectCG: CGRect? = statusControlsPanel.isVisible
            ? appKitRectToCG(statusControlsPanel.frame)
            : nil
        SkydiveOwnWindowRegistry.shared.setWindows(
            [
                .init(windowNumber: panel.windowNumber, screenRectCG: mainRectCG),
                .init(windowNumber: statusControlsPanel.windowNumber, screenRectCG: controlsRectCG),
            ],
            for: ObjectIdentifier(self)
        )
    }

    public func show() {
        let wasHidden = !panel.isVisible && !isAwaitingRevealFlight
        let wasFlyingToDock = (flightController.activeDirection == .toDock)
        let reduceMotion = reduceMotionProvider()

        repositionToActiveScreenIfNeeded(animated: false)
        applyOverlaySharingType(to: panel)
        syncOwnAuxiliaryWindows()

        let shouldAnimateReveal = !reduceMotion
            && !state.isTextComposing
            && (wasFlyingToDock || (wasHidden && hasHiddenAtLeastOnce))

        if shouldAnimateReveal {
            // Keep main panel hidden & non-interactive while carrier flies from Dock so it never
            // runs a second parallel Metal DisplayLink or intercepts clicks over transparent bounds.
            isAwaitingRevealFlight = true
            focusCoordinator.isPanelHidden = true
            findBlossomHostView(in: hostingView)?.stop()
            panel.allowsKeyFocus = false
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            syncComposerScreenRect(for: panel.frame, visible: false)

            let targetCenter = Self.visibleContentCenter(for: panel.frame)
            let targetScreen = panel.screen ?? ActiveDisplayResolver.currentActiveScreen()
            let flightState = currentFlightSurfaceState()
            flightController.flyFromDock(
                to: targetCenter,
                screen: targetScreen,
                surfaceState: flightState,
                reduceMotion: false
            ) { [weak self] in
                guard let self, self.isAwaitingRevealFlight else { return }
                self.isAwaitingRevealFlight = false
                self.focusCoordinator.isPanelHidden = false
                self.panel.alphaValue = 1.0
                self.panel.ignoresMouseEvents = false
                applyOverlaySharingType(to: self.panel)
                orderOverlayPanelFront(self.panel)
                self.syncComposerScreenRect(for: self.panel.frame, visible: true)
            }
            return
        }

        flightController.cancel()
        isAwaitingRevealFlight = false
        focusCoordinator.isPanelHidden = false
        panel.alphaValue = 1.0
        panel.ignoresMouseEvents = false
        if state.isTextComposing {
            panel.allowsKeyFocus = true
            orderOverlayPanelKeyOrBack(panel, activateApp: false)
        } else {
            panel.allowsKeyFocus = false
            orderOverlayPanelFront(panel)
        }
        syncComposerScreenRect(for: panel.frame, visible: true)
    }

    public var isPanelVisible: Bool { panel.isVisible || isAwaitingRevealFlight }

    public func hide() {
        let wasVisible = panel.isVisible
        let wasRevealing = isAwaitingRevealFlight
        let startCenter = Self.visibleContentCenter(for: panel.frame)
        let sourceScreen = panel.screen ?? ActiveDisplayResolver.currentActiveScreen()
        let flightState = currentFlightSurfaceState()
        let reduceMotion = reduceMotionProvider()

        transitionEnvelopeTask?.cancel()
        transitionEnvelopeTask = nil
        focusCoordinator.activeTransitionEnvelope = nil
        focusCoordinator.isPanelHidden = true
        isAwaitingRevealFlight = false
        hasHiddenAtLeastOnce = true
        hoverCoordinator.reset()
        flexCoordinator.reset()
        liveComposingLayoutOverride = nil
        lastObservedPanelOrigin = nil
        lastObservedMoveTime = nil
        if state.isTextComposing {
            releaseFocusAndRestoreExternalApp()
        } else {
            panel.allowsKeyFocus = false
        }
        findBlossomHostView(in: hostingView)?.stop()
        panel.alphaValue = 1.0
        panel.ignoresMouseEvents = false
        panel.orderOut(nil)
        syncComposerScreenRect(for: panel.frame, visible: false)

        if (wasVisible || wasRevealing) && !reduceMotion {
            flightController.flyToDock(
                from: startCenter,
                screen: sourceScreen,
                surfaceState: flightState,
                reduceMotion: false
            )
        } else if reduceMotion || flightController.activeDirection != .toDock {
            flightController.cancel()
        }
    }

    public func toggleVisibility() {
        if isPanelVisible {
            hide()
        } else {
            show()
        }
    }

    public func focusTextInput() {
        // Record the external frontmost app BEFORE activating CopilotSkydive for text input.
        ExternalAppTracker.shared.captureFrontmostIfExternal()
        flightController.cancel()
        isAwaitingRevealFlight = false
        focusCoordinator.isPanelHidden = false
        hoverCoordinator.reset()
        panel.alphaValue = 1.0
        panel.ignoresMouseEvents = false
        state.isExpanded = true
        state.isTextComposing = true
        if state.phase == .idle {
            state.phase = .composing
        }
        repositionToActiveScreenIfNeeded(animated: true)
        applyOverlaySharingType(to: panel)
        panel.allowsKeyFocus = true
        orderOverlayPanelKeyOrBack(panel, activateApp: true)
        focusCoordinator.requestFocus()
        syncComposerScreenRect(for: panel.frame, visible: true)
    }

    private static func visibleContentCenter(for panelFrame: NSRect) -> CGPoint {
        let contentW = max(1, panelFrame.width - Metrics.padX * 2)
        let contentH = max(1, panelFrame.height - Metrics.padTop - Metrics.padBottom)
        return CGPoint(
            x: panelFrame.minX + Metrics.padX + contentW * 0.5,
            y: panelFrame.minY + Metrics.padBottom + contentH * 0.5
        )
    }

    private func currentFlightSurfaceState() -> BlossomSurfaceState {
        let mode = SkydiveHUDMode.resolve(for: state)
        let isMuted = SkydiveHUDMode.isMutedBlossom(mode: mode, phase: state.phase, isMuted: state.isMuted)
        let isDark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let capsuleSize: CGSize
        if mode == .composing {
            let layout = liveComposingLayoutOverride ?? Self.composingLayout(for: state.composerText)
            capsuleSize = CGSize(width: layout.width, height: layout.height)
        } else {
            capsuleSize = CGSize(width: Metrics.idleCapsuleWidth, height: Metrics.capsuleHeight)
        }
        return BlossomSurfaceState(
            blossomProgress: mode.blossomProgress,
            capsuleSize: capsuleSize,
            blossomDiameter: Metrics.orbCoreDiameter,
            voiceLevel: 0,
            isVoiceActive: mode == .listeningBlossom,
            isWorking: mode == .workingBlossom,
            isMuted: isMuted,
            isHovering: false,
            isPressed: false,
            isDormant: false,
            reduceMotion: false,
            isDarkAppearance: isDark
        )
    }

    private func flushLiveComposerEditorText() -> String? {
        guard let textView = panel.firstResponder as? GrowingComposerTextView else {
            return nil
        }
        if textView.hasMarkedText() {
            textView.unmarkText()
        }
        return textView.string
    }

    private func findBlossomHostView(in root: NSView?) -> BlossomHostView? {
        guard let root else { return nil }
        if let host = root as? BlossomHostView { return host }
        for subview in root.subviews {
            if let found = findBlossomHostView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func findView(withAccessibilityIdentifier identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier { return root }
        for subview in root.subviews {
            if let found = findView(withAccessibilityIdentifier: identifier, in: subview) {
                return found
            }
        }
        return nil
    }

    /// Drops Composer key focus cleanly while keeping the floating HUD visible, and reactivates
    /// the previously active external application so subsequent screenshots target it.
    public func releaseFocusAndRestoreExternalApp() {
        liveComposingLayoutOverride = nil
        if state.isTextComposing {
            state.isTextComposing = false
        }
        panel.makeFirstResponder(nil)
        if panel.isKeyWindow {
            panel.resignKey()
        }
        panel.allowsKeyFocus = false
        if !focusCoordinator.isPanelHidden && panel.isVisible && flightController.activeDirection != .toDock {
            orderOverlayPanelFront(panel)
        }
        ExternalAppTracker.shared.reactivateLastExternalApp()
    }

    /// Exact CoreText/NSLayoutManager layout for State B (`composing`), scaling width across `308...384pt`
    /// and height from `44pt` up to 4 lines before switching to smooth internal vertical scrolling.
    nonisolated public static func composingLayout(for draftText: String) -> GrowingComposerLayout {
        GrowingComposerMetrics.computeLayout(
            text: draftText,
            minWidth: Metrics.composingMinWidth,
            maxWidth: Metrics.composingMaxWidth,
            singleLineHeight: Metrics.capsuleHeight,
            maxLines: Metrics.composingMaxLines,
            chromeHorizontalInset: Metrics.composingChromeHorizontalInset
        )
    }

    /// Real glyph-measured width of State B (`composing`), scaling continuously across `308...384pt`.
    nonisolated public static func composingWidth(for draftText: String) -> CGFloat {
        composingLayout(for: draftText).width
    }

    /// Real glyph-measured height of State B (`composing`), growing from `44pt` up to 4 lines.
    nonisolated public static func composingHeight(for draftText: String) -> CGFloat {
        composingLayout(for: draftText).height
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
        let pPhase = state.$phase.removeDuplicates()
        let pVoice = state.$isVoiceActive.removeDuplicates()
        let pComposing = state.$isTextComposing.removeDuplicates()
        let pDraft = state.$composerText
            .map { text -> DraftLayoutBucket in
                let layout = Self.composingLayout(for: text)
                return DraftLayoutBucket(width: layout.width, height: layout.height)
            }
            .removeDuplicates()
        let pError = state.$lastError
            .map { !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .removeDuplicates()

        Publishers.CombineLatest4(pPhase, pVoice, pComposing, pDraft)
            .combineLatest(pError)
            .map { tuple, hasError -> PanelLayoutSnapshot in
                PanelLayoutSnapshot(
                    phase: tuple.0,
                    isVoiceActive: tuple.1,
                    isTextComposing: tuple.2,
                    composingWidth: tuple.3.width,
                    composingHeight: tuple.3.height,
                    hasError: hasError
                )
            }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] snapshot in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleLayoutSnapshotChange(snapshot)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleLayoutSnapshotChange(snapshot)
                    }
                }
            }
            .store(in: &cancellables)

        // Sync minimalist status pill + Stop/Unmute controls synchronously on main thread
        // (matching `handleLayoutSnapshotChange`) so Blossom mode and Status Pill never desync for even 1 frame.
        Publishers.CombineLatest4(
            state.$phase.removeDuplicates(),
            state.$isVoiceActive.removeDuplicates(),
            state.$isMuted.removeDuplicates(),
            state.$isTextComposing.removeDuplicates()
        )
        .combineLatest(
            state.$lastError
                .map { !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .removeDuplicates(),
            state.$voiceHotkeyLabel.removeDuplicates()
        )
        .map { tuple, hasError, hotkeyLabel -> StatusPillStateSnapshot in
            StatusPillStateSnapshot(
                phase: tuple.0,
                isVoiceActive: tuple.1,
                isMuted: tuple.2,
                isTextComposing: tuple.3,
                hasError: hasError,
                hotkeyLabel: hotkeyLabel
            )
        }
        .removeDuplicates()
        .dropFirst()
        .sink { [weak self] snapshot in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncStatusPillPanels(stateSnapshot: snapshot)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.syncStatusPillPanels(stateSnapshot: snapshot)
                }
            }
        }
        .store(in: &cancellables)

        state.blossomStatus.taskTitleDidChange
            .sink { [weak self] newTitle in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.syncStatusPillPanels(taskTitleOverride: newTitle)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.syncStatusPillPanels(taskTitleOverride: newTitle)
                    }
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

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePanelDidResignKey()
                }
            }
            .store(in: &cancellables)
    }

    private func handlePanelDidResignKey() {
        let recentlyRequestedFocus = (CFAbsoluteTimeGetCurrent() - focusCoordinator.lastFocusRequestAt) < 0.15
        guard !recentlyRequestedFocus, state.isTextComposing else { return }
        // Preserve typed draft when user clicks away to another app without stealing focus back.
        liveComposingLayoutOverride = nil
        state.isTextComposing = false
        if state.phase == .composing {
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        panel.allowsKeyFocus = false
    }

    private func handleLiveComposingLayoutChange(_ layout: GrowingComposerLayout) {
        guard state.isTextComposing || state.phase == .composing else { return }
        guard liveComposingLayoutOverride != layout else { return }
        liveComposingLayoutOverride = layout
        let hasError = !(state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let snapshot = PanelLayoutSnapshot(
            phase: state.phase,
            isVoiceActive: state.isVoiceActive,
            isTextComposing: state.isTextComposing,
            composingWidth: layout.width,
            composingHeight: layout.height,
            hasError: hasError
        )
        handleLayoutSnapshotChange(snapshot)
    }

    private func handleLayoutSnapshotChange(_ snapshot: PanelLayoutSnapshot) {
        if snapshot.isTextComposing {
            if hoverCoordinator.isHovering {
                hoverCoordinator.reset()
            }
        } else {
            liveComposingLayoutOverride = nil
            panel.allowsKeyFocus = false
        }

        let newMode = SkydiveHUDMode.resolve(
            phase: snapshot.phase,
            isVoiceActive: snapshot.isVoiceActive,
            isTextComposing: snapshot.isTextComposing
        )
        let targetSize = Self.panelSize(
            phase: snapshot.phase,
            isVoiceActive: snapshot.isVoiceActive,
            isTextComposing: snapshot.isTextComposing,
            composingWidth: snapshot.composingWidth,
            composingHeight: snapshot.composingHeight,
            hasError: snapshot.hasError
        )
        let targetContentSize = CGSize(
            width: max(1, targetSize.width - Metrics.padX * 2),
            height: max(1, targetSize.height - Metrics.padTop - Metrics.padBottom)
        )

        let previousMode = lastLayoutMode
        let previousContentSize = lastTargetContentSize
        lastLayoutMode = newMode
        lastTargetContentSize = targetContentSize

        let reduceMotion = reduceMotionProvider()
        let isBlossomTransition = (previousMode.isBlossomMode != newMode.isBlossomMode)
        let activeInkWidth = focusCoordinator.submittedInkSnapshot?.sourceWidth
        let needsInkEnvelope = (activeInkWidth != nil && targetContentSize.width < (activeInkWidth ?? 0) - 0.5)

        let statusSnapshot = StatusPillStateSnapshot(
            phase: snapshot.phase,
            isVoiceActive: snapshot.isVoiceActive,
            isMuted: state.isMuted,
            isTextComposing: snapshot.isTextComposing,
            hasError: snapshot.hasError,
            hotkeyLabel: state.voiceHotkeyLabel
        )
        var didApplyEnvelopeSynchronously = false
        var didExpandSynchronously = false

        if hasPositionedOnce && panel.isVisible && !reduceMotion && (isBlossomTransition || needsInkEnvelope) {
            let currentEnvelopeContent = focusCoordinator.activeTransitionEnvelope?.contentSize ?? .zero
            let envelopePrevSize = CGSize(
                width: max(previousContentSize.width, max(activeInkWidth ?? 0, currentEnvelopeContent.width)),
                height: max(previousContentSize.height, currentEnvelopeContent.height)
            )
            let envelope = ComposerTransitionEnvelope.resolve(
                from: envelopePrevSize,
                to: targetContentSize
            )
            focusCoordinator.activeTransitionEnvelope = envelope
            let visible = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            let envelopeFrame = Self.computeAnchoredFrame(
                anchorTopCenter: anchorTopCenter,
                size: envelope.panelSize,
                visibleFrame: visible
            )
            applyPanelFrame(envelopeFrame, animated: false, statusSnapshot: statusSnapshot)
            didApplyEnvelopeSynchronously = true

            transitionEnvelopeTask?.cancel()
            transitionEnvelopeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.transitionEnvelopeDurationNs)
                guard let self, !Task.isCancelled else { return }
                self.focusCoordinator.activeTransitionEnvelope = nil
                self.resizePanelToFit(animated: false)
            }
        } else {
            if let activeEnvelope = focusCoordinator.activeTransitionEnvelope {
                let mustCancelEnvelope = reduceMotion
                    || !panel.isVisible
                    || newMode == .composing
                    || targetContentSize.width > activeEnvelope.contentSize.width + 0.5
                    || targetContentSize.height > activeEnvelope.contentSize.height + 0.5
                if mustCancelEnvelope {
                    transitionEnvelopeTask?.cancel()
                    transitionEnvelopeTask = nil
                    focusCoordinator.activeTransitionEnvelope = nil
                }
            }
            if hasPositionedOnce && focusCoordinator.activeTransitionEnvelope == nil {
                let current = panel.frame
                let isExpanding = targetSize.width > current.width + 0.5
                    || targetSize.height > current.height + 0.5
                if isExpanding || reduceMotion {
                    let visible = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                    let targetFrame = Self.computeAnchoredFrame(
                        anchorTopCenter: anchorTopCenter,
                        size: targetSize,
                        visibleFrame: visible
                    )
                    applyPanelFrame(targetFrame, animated: false, statusSnapshot: statusSnapshot)
                    didExpandSynchronously = true
                }
            }
        }

        reconcileTask?.cancel()
        reconcileTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            if self.state.isTextComposing {
                if self.hoverCoordinator.isHovering {
                    self.hoverCoordinator.reset()
                }
            } else {
                self.panel.allowsKeyFocus = false
            }
            self.resizePanelToFit(animated: !didApplyEnvelopeSynchronously)
            if didExpandSynchronously || didApplyEnvelopeSynchronously {
                self.syncHostingViewFrame(to: self.panel.frame.size)
                self.panel.invalidateShadow()
            } else {
                self.reconcileHostingViewFrameIfNeeded()
            }
            self.syncStatusPillPanels()
        }
    }

    private func applyUserDragOrigin(_ origin: CGPoint) {
        lastObservedPanelOrigin = nil
        lastObservedMoveTime = nil
        isProgrammaticFrameChange = true
        panel.setFrameOrigin(origin)
        isProgrammaticFrameChange = false
        anchorTopCenter = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
        syncComposerScreenRect(for: panel.frame, visible: panel.isVisible)
    }

    private func finalizeUserDrag() {
        lastObservedPanelOrigin = nil
        lastObservedMoveTime = nil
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
        let origin = panel.frame.origin
        let now = CACurrentMediaTime()
        if let prevOrigin = lastObservedPanelOrigin,
           let prevTime = lastObservedMoveTime,
           (now - prevTime) <= 0.15
        {
            let delta = CGVector(dx: origin.x - prevOrigin.x, dy: origin.y - prevOrigin.y)
            let dt = now - prevTime
            let mouse = NSEvent.mouseLocation
            let contentW = max(1, panel.frame.width - Metrics.padX * 2)
            let contentH = max(1, panel.frame.height - Metrics.padTop - Metrics.padBottom)
            let localX = (mouse.x - (panel.frame.minX + Metrics.padX)) / contentW
            let localY = (mouse.y - (panel.frame.minY + Metrics.padBottom)) / contentH
            let pullPoint = SIMD2(
                min(1.0, max(-1.0, Double(localX * 2.0 - 1.0))),
                min(1.0, max(-1.0, Double(localY * 2.0 - 1.0)))
            )
            flexCoordinator.updateDragVelocity(
                delta: delta,
                pullPoint: pullPoint,
                dt: dt,
                reduceMotion: reduceMotionProvider()
            )
        }
        lastObservedPanelOrigin = origin
        lastObservedMoveTime = now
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

    private func syncStatusPillPanels(
        composerFrame: NSRect? = nil,
        composerVisible: Bool? = nil,
        stateSnapshot: StatusPillStateSnapshot? = nil,
        taskTitleOverride: String? = nil
    ) {
        let isComposerShown = composerVisible ?? panel.isVisible
        let phase = stateSnapshot?.phase ?? state.phase
        let isVoiceActive = stateSnapshot?.isVoiceActive ?? state.isVoiceActive
        let isMuted = stateSnapshot?.isMuted ?? state.isMuted
        let isTextComposing = stateSnapshot?.isTextComposing ?? state.isTextComposing
        let hasError = stateSnapshot?.hasError
            ?? !(state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hotkeyLabel = stateSnapshot?.hotkeyLabel ?? state.voiceHotkeyLabel
        let taskTitle = taskTitleOverride ?? state.blossomStatus.taskTitle

        let mode = SkydiveHUDMode.resolve(
            phase: phase,
            isVoiceActive: isVoiceActive,
            isTextComposing: isTextComposing
        )
        let presentation = BlossomStatusPillPresentation.resolve(
            hudMode: mode,
            isMuted: SkydiveHUDMode.isMutedBlossom(mode: mode, phase: phase, isMuted: isMuted),
            taskTitle: taskTitle,
            hasError: hasError,
            hotkeyLabel: hotkeyLabel
        )
        let metrics = BlossomStatusPillLayout.measure(for: presentation)
        statusPillCoordinator.update(presentation: presentation, metrics: metrics)
        statusControlsHostingView.currentMetrics = presentation.isVisible ? metrics : nil

        guard isComposerShown && !isAwaitingRevealFlight && presentation.isVisible else {
            if statusControlsPanel.isVisible {
                statusControlsPanel.orderOut(nil)
            }
            if statusPillPanel.isVisible {
                statusPillPanel.orderOut(nil)
            }
            syncOwnAuxiliaryWindows()
            return
        }

        let visible = (panel.screen ?? ActiveDisplayResolver.currentActiveScreen())?.visibleFrame
        let baseFrame: NSRect
        if let explicit = composerFrame {
            baseFrame = explicit
        } else if programmaticAnimationCount > 0 {
            baseFrame = lastTargetPanelFrame ?? panel.frame
        } else if hasPositionedOnce && focusCoordinator.activeTransitionEnvelope == nil, let snap = stateSnapshot {
            let targetSize = Self.panelSize(
                phase: snap.phase,
                isVoiceActive: snap.isVoiceActive,
                isTextComposing: snap.isTextComposing,
                composingWidth: Self.composingWidth(for: state.composerText),
                composingHeight: Self.composingHeight(for: state.composerText),
                hasError: snap.hasError
            )
            baseFrame = Self.computeAnchoredFrame(
                anchorTopCenter: anchorTopCenter,
                size: targetSize,
                visibleFrame: visible
            )
        } else {
            baseFrame = panel.frame
        }
        let pillFrame = BlossomStatusPillLayout.pillPanelFrame(
            forComposerPanelFrame: baseFrame,
            visibleFrame: visible
        )
        let controlsFrame = BlossomStatusPillLayout.controlsPanelFrame(
            forPillPanelFrame: pillFrame,
            metrics: metrics
        )

        if abs(statusPillPanel.frame.origin.x - pillFrame.origin.x) > 0.5
            || abs(statusPillPanel.frame.origin.y - pillFrame.origin.y) > 0.5
            || abs(statusPillPanel.frame.width - pillFrame.width) > 0.5
            || abs(statusPillPanel.frame.height - pillFrame.height) > 0.5 {
            statusPillPanel.setFrame(pillFrame, display: true)
        }
        if abs(statusControlsPanel.frame.origin.x - controlsFrame.origin.x) > 0.5
            || abs(statusControlsPanel.frame.origin.y - controlsFrame.origin.y) > 0.5
            || abs(statusControlsPanel.frame.width - controlsFrame.width) > 0.5
            || abs(statusControlsPanel.frame.height - controlsFrame.height) > 0.5 {
            statusControlsPanel.setFrame(controlsFrame, display: true)
            statusControlsHostingView.frame = NSRect(origin: .zero, size: controlsFrame.size)
        }

        applyOverlaySharingType(to: statusPillPanel)
        applyOverlaySharingType(to: statusControlsPanel)
        if !statusPillPanel.isVisible {
            orderOverlayPanelFront(statusPillPanel)
        }
        if !statusControlsPanel.isVisible {
            orderOverlayPanelFront(statusControlsPanel)
        }
        if statusPillPanel.windowNumber > 0 {
            statusControlsPanel.order(.above, relativeTo: statusPillPanel.windowNumber)
        }
        syncOwnAuxiliaryWindows()
    }

    private func syncComposerScreenRect(
        for frame: NSRect,
        visible: Bool,
        statusSnapshot: StatusPillStateSnapshot? = nil
    ) {
        guard visible else {
            state.composerScreenRectCG = nil
            syncStatusPillPanels(composerFrame: frame, composerVisible: false, stateSnapshot: statusSnapshot)
            return
        }
        let primaryHeight = NSScreen.screens.first?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        state.composerScreenRectCG = Self.visibleContentRectCG(
            panelFrame: frame,
            primaryScreenHeight: primaryHeight
        )
        syncStatusPillPanels(composerFrame: frame, composerVisible: true, stateSnapshot: statusSnapshot)
    }

    /// Single-press `Esc` while the Composing capsule is key dismisses composing while preserving any
    /// unsent draft text (unless explicitly cleared via the close button or context menu) and restores
    /// external app focus without interrupting background work (background interrupt uses double-Esc).
    private func handleEscape() {
        guard state.isTextComposing || state.phase == .composing else { return }
        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
            NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: false)
        }
        releaseFocusAndRestoreExternalApp()
    }

    /// Computes exact top-center panel size directly from emitted HUD state fields so synchronous
    /// observers can expand the backing `NSPanel` before SwiftUI mounts wider or multi-line views.
    nonisolated internal static func panelSize(
        phase: AgentPhase,
        isVoiceActive: Bool,
        isTextComposing: Bool,
        composingWidth: CGFloat,
        composingHeight: CGFloat = Metrics.capsuleHeight,
        hasError: Bool
    ) -> CGSize {
        let mode = SkydiveHUDMode.resolve(
            phase: phase,
            isVoiceActive: isVoiceActive,
            isTextComposing: isTextComposing
        )
        let contentSize: CGSize

        switch mode {
        case .idleCapsule:
            let width = hasError ? max(Metrics.idleCapsuleWidth, Metrics.auxStripWidth) : Metrics.idleCapsuleWidth
            let height = Metrics.capsuleHeight + (hasError ? (Metrics.auxStripSpacing + Metrics.auxStripHeight) : 0)
            contentSize = CGSize(width: width, height: height)

        case .composing:
            contentSize = CGSize(
                width: max(Metrics.composingMinWidth, composingWidth),
                height: max(Metrics.capsuleHeight, composingHeight)
            )

        case .listeningBlossom, .workingBlossom:
            let width = hasError ? max(Metrics.orbCoreDiameter, Metrics.auxStripWidth) : Metrics.orbCoreDiameter
            let height = Metrics.orbCoreDiameter + (hasError ? (Metrics.auxStripSpacing + Metrics.auxStripHeight) : 0)
            contentSize = CGSize(width: width, height: height)
        }

        return CGSize(
            width: contentSize.width + Metrics.padX * 2,
            height: contentSize.height + Metrics.padTop + Metrics.padBottom
        )
    }

    /// Computes exact top-center panel size across all 4 `SkydiveHUDMode` states.
    /// Deliberately invariant to `isHovering` and across Listening / Muted / Working Blossom transitions
    /// so hovering or muting NEVER resizes or flickers the NSPanel.
    internal static func panelSize(
        for state: AppState,
        isHovering: Bool = false,
        composingLayoutOverride: GrowingComposerLayout? = nil
    ) -> CGSize {
        _ = isHovering
        let hasError = !(state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let layout = composingLayoutOverride ?? Self.composingLayout(for: state.composerText)
        return panelSize(
            phase: state.phase,
            isVoiceActive: state.isVoiceActive,
            isTextComposing: state.isTextComposing,
            composingWidth: layout.width,
            composingHeight: layout.height,
            hasError: hasError
        )
    }

    internal func resizePanelToFit(animated: Bool) {
        if !hasPositionedOnce {
            centerAtTop()
            return
        }

        let newSize: CGSize
        if let envelope = focusCoordinator.activeTransitionEnvelope {
            newSize = envelope.panelSize
        } else {
            newSize = Self.panelSize(
                for: state,
                isHovering: false,
                composingLayoutOverride: state.isTextComposing ? liveComposingLayoutOverride : nil
            )
        }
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
            reconcileHostingViewFrameIfNeeded()
            syncStatusPillPanels(composerFrame: targetFrame, composerVisible: panel.isVisible)
            return
        }

        // Expand transparent backing NSPanel immediately so SwiftUI & multi-line editor never clip.
        let isExpanding = targetFrame.width > current.width + 0.5 || targetFrame.height > current.height + 0.5
        applyPanelFrame(targetFrame, animated: animated && !isExpanding)
    }

    private func syncHostingViewFrame(to size: CGSize) {
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
    }

    private func reconcileHostingViewFrameIfNeeded() {
        let expectedSize = panel.frame.size
        let hostFrame = hostingView.frame
        if abs(hostFrame.origin.x) > 0.5
            || abs(hostFrame.origin.y) > 0.5
            || abs(hostFrame.width - expectedSize.width) > 0.5
            || abs(hostFrame.height - expectedSize.height) > 0.5 {
            syncHostingViewFrame(to: expectedSize)
            panel.invalidateShadow()
        }
    }

    private func applyPanelFrame(
        _ targetFrame: NSRect,
        animated: Bool,
        statusSnapshot: StatusPillStateSnapshot? = nil
    ) {
        frameTransitionGeneration &+= 1
        let generation = frameTransitionGeneration
        lastTargetPanelFrame = targetFrame

        let shouldAnimate = animated && panel.isVisible && !reduceMotionProvider()
        if shouldAnimate {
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
                    guard self.frameTransitionGeneration == generation else { return }
                    self.syncHostingViewFrame(to: self.panel.frame.size)
                    self.panel.invalidateShadow()
                    self.syncStatusPillPanels(
                        composerFrame: self.panel.frame,
                        composerVisible: self.panel.isVisible
                    )
                }
            })
            isProgrammaticFrameChange = false
        } else {
            isProgrammaticFrameChange = true
            if programmaticAnimationCount > 0 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    panel.animator().setFrame(targetFrame, display: false)
                }
            }
            panel.setFrame(targetFrame, display: true)
            syncHostingViewFrame(to: targetFrame.size)
            panel.invalidateShadow()
            isProgrammaticFrameChange = false
        }
        syncComposerScreenRect(for: targetFrame, visible: panel.isVisible, statusSnapshot: statusSnapshot)
    }
}

// MARK: - HUD Presentation & Interaction Helpers

public enum CollapsedOrbStyle {
    /// Floating 6-petal Metal Blossom renders purely transparently over the desktop without a dark platter.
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

/// Centralized, testable interaction handlers for the Unified Liquid Glass Capsule <-> 6-Petal Blossom HUD.
public enum NativeHUDInteraction {
    public static func isBusyPhase(_ phase: AgentPhase) -> Bool {
        phase == .thinking || phase == .working || phase == .responding
    }

    /// Single-click action on the 68pt 6-petal Blossom:
    /// - `Working` (`thinking` / `working` / `responding`): immediately interrupts active execution (`onInterrupt`)
    /// - `Listening` / `Muted`: stops voice session and smoothly reverses Blossom (`1 -> 0`) into `idleCapsule`
    @MainActor
    public static func handleOrbTap(state: AppState) {
        if isBusyPhase(state.phase) {
            state.onInterrupt?()
        } else if state.isVoiceActive || state.phase == .listening || state.phase == .muted {
            state.onToggleVoice?()
        }
    }

    /// Tapping the always-visible Stop circle stops EVERYTHING via the unified `onStopAll` path
    /// (cancels any active task/commands even while muted, stops voice capture, plays at most one cue,
    /// and reverses the 6-petal Blossom `1 -> 0` cleanly back into the `Control computer` capsule).
    @MainActor
    public static func handleStopButtonTap(state: AppState) {
        if let onStopAll = state.onStopAll {
            onStopAll()
            return
        }
        let wasBusy = isBusyPhase(state.phase)
        let wasVoiceActive = state.isVoiceActive || state.phase == .listening || state.phase == .muted
        if wasBusy {
            state.onInterrupt?()
        }
        if wasVoiceActive || state.isVoiceActive {
            state.onToggleVoice?()
        }
    }

    /// Tapping the Unmute circle in Muted state unmutes microphone capture without ending the voice session.
    @MainActor
    public static func handleUnmuteButtonTap(state: AppState) {
        if state.isVoiceActive && (state.isMuted || state.phase == .muted) {
            state.onToggleMute?()
        }
    }

    /// Submits non-empty text from the multi-line composer, captures full source capsule width for
    /// `SubmittedInkSnapshot` dissolve, and either retains focus (`keepFocusAfterSubmit == true`)
    /// or releases focus cleanly back to the external macOS app (`keepFocusAfterSubmit == false`, default).
    @MainActor
    @discardableResult
    public static func submitComposerText(state: AppState, overrideText: String? = nil) -> Bool {
        let rawDraft = overrideText ?? state.composerText
        let prompt = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return false }
        let sourceWidth = ComposerPanelController.composingWidth(for: rawDraft)
        let snapshot = SubmittedInkSnapshot(text: prompt, sourceWidth: sourceWidth)
        state.onSubmittedInk?(snapshot)
        state.composerText = ""
        if state.keepFocusAfterSubmit {
            state.isTextComposing = true
            state.onSubmitText?(prompt)
        } else {
            state.isTextComposing = false
            if state.phase == .composing {
                state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
            }
            state.onReleaseFocus?()
            state.onSubmitText?(prompt)
        }
        return true
    }

    /// Collapses inline text composing cleanly without interrupting active work.
    /// Preserves unsent draft by default (`clearDraft == false`) unless explicitly cleared.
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

// MARK: - SwiftUI Unified Liquid Glass Capsule <-> 6-Petal Metal Blossom HUD

private struct ComposerRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var state: AppState
    @ObservedObject var focusCoordinator: ComposerFocusCoordinator
    @ObservedObject var hoverCoordinator: HUDHoverCoordinator
    let flexCoordinator: HUDFlexCoordinator
    let dragBridge: HUDDragBridge
    let onBeginComposing: () -> Void
    let onEscapeComposing: () -> Void
    let onLiveComposingLayoutChange: (GrowingComposerLayout) -> Void
    let onFlushLiveEditorText: () -> String?
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat

    @State private var isBlossomPressed: Bool = false
    @State private var isCapsulePressed: Bool = false
    @State private var isCapsuleDormant: Bool = true
    @State private var reverseMorphSettleTask: Task<Void, Never>? = nil
    @State private var liveComposingLayout: GrowingComposerLayout? = nil

    private var mode: SkydiveHUDMode {
        SkydiveHUDMode.resolve(for: state)
    }

    private var isMutedBlossom: Bool {
        SkydiveHUDMode.isMutedBlossom(mode: mode, phase: state.phase, isMuted: state.isMuted)
    }

    private var trimmedDraft: String {
        state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isBusy: Bool {
        NativeHUDInteraction.isBusyPhase(state.phase)
    }

    private var trimmedError: String {
        (state.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeComposingLayout: GrowingComposerLayout {
        liveComposingLayout ?? ComposerPanelController.composingLayout(for: state.composerText)
    }

    private var activeCapsuleSize: CGSize {
        if mode == .composing {
            return CGSize(width: activeComposingLayout.width, height: activeComposingLayout.height)
        }
        return CGSize(
            width: ComposerPanelController.Metrics.idleCapsuleWidth,
            height: ComposerPanelController.Metrics.capsuleHeight
        )
    }

    private var surfaceWidth: CGFloat {
        mode.isBlossomMode ? ComposerPanelController.Metrics.orbCoreDiameter : activeCapsuleSize.width
    }

    private var surfaceHeight: CGFloat {
        mode.isBlossomMode ? ComposerPanelController.Metrics.orbCoreDiameter : activeCapsuleSize.height
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)

        VStack(alignment: .center, spacing: ComposerPanelController.Metrics.auxStripSpacing) {
            unifiedPrimarySurface(palette: palette)

            if mode != .composing, !trimmedError.isEmpty {
                errorMicroPill(trimmedError, palette: palette)
                    .transition(.opacity)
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
            if state.isVoiceActive {
                Button(state.isMuted ? "取消静音" : "静音麦克风") {
                    state.onToggleMute?()
                }
            }
            Button("键入指令 (⌥K)") {
                onBeginComposing()
            }
            if !trimmedDraft.isEmpty {
                Button("清空草稿") {
                    state.composerText = ""
                }
            }
            if isBusy {
                Button("中断当前任务 (双击 Esc)") {
                    state.onInterrupt?()
                }
            }
            Divider()
            Toggle("语音提示音", isOn: $state.voiceCueSoundsEnabled)
            Toggle("发送后保持焦点", isOn: $state.keepFocusAfterSubmit)
            Divider()
            if state.hasDesktopAnnotations {
                Button("清除屏幕标注") {
                    state.requestClearDesktopAnnotations()
                }
            }
            Button("历史记录…") {
                state.onOpenNotes?()
            }
            Button("系统权限检查…") {
                state.onOpenPermissions?()
            }
            Divider()
            Button(mode.isBlossomMode ? "隐藏悬浮花瓣" : "隐藏悬浮条") {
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
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.26, dampingFraction: 0.84),
            value: mode
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.16),
            value: trimmedError.isEmpty
        )
        .onChange(of: mode) { oldMode, newMode in
            reverseMorphSettleTask?.cancel()
            reverseMorphSettleTask = nil

            if newMode != .composing {
                liveComposingLayout = nil
            }
            if newMode.isBlossomMode {
                isCapsulePressed = false
                isCapsuleDormant = false
            } else {
                isBlossomPressed = false
                if oldMode.isBlossomMode && !reduceMotion {
                    isCapsuleDormant = false
                    reverseMorphSettleTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: ComposerPanelController.transitionEnvelopeDurationNs)
                        guard !Task.isCancelled else { return }
                        isCapsuleDormant = true
                    }
                } else {
                    isCapsuleDormant = true
                }
            }
        }
        .onChange(of: state.isTextComposing) { _, composing in
            if composing {
                hoverCoordinator.reset()
            } else {
                liveComposingLayout = nil
            }
        }
        .onDisappear {
            reverseMorphSettleTask?.cancel()
            reverseMorphSettleTask = nil
            flexCoordinator.reset()
        }
    }

    // MARK: - Single Persistent Morphing Primary Surface (Idle <-> Composing <-> 6-Petal Blossom)

    private func unifiedPrimarySurface(palette: GlassPalette) -> some View {
        let isBlossom = mode.isBlossomMode
        let showClose = (mode == .composing) ? true : hoverCoordinator.isHovering
        let closeDiameter = isBlossom
            ? ComposerPanelController.Metrics.orbCloseDiameter
            : ComposerPanelController.Metrics.capsuleCloseDiameter
        let closeHelpText: String = {
            if mode == .composing {
                return (state.isVoiceActive || isBusy || !trimmedDraft.isEmpty) ? "清空并收起 (Esc)" : "关闭 (Esc)"
            }
            return isBlossom ? "隐藏悬浮花瓣" : "隐藏悬浮条"
        }()

        let envelope = focusCoordinator.activeTransitionEnvelope
        let containerWidth = max(surfaceWidth, envelope?.contentSize.width ?? surfaceWidth)
        let containerHeight = max(surfaceHeight, envelope?.contentSize.height ?? surfaceHeight)
        let blossomViewportWidth = envelope?.blossomViewportSize.width
            ?? max(surfaceWidth + 24, ComposerPanelController.Metrics.orbCoreDiameter + 20)
        let blossomViewportHeight = envelope?.blossomViewportSize.height
            ?? max(surfaceHeight + 24, ComposerPanelController.Metrics.orbCoreDiameter + 20)
        let inkSnapshot = focusCoordinator.submittedInkSnapshot
        let inkWidth = max(surfaceWidth, inkSnapshot?.sourceWidth ?? surfaceWidth)
        let inkHeight = max(surfaceHeight, ComposerPanelController.Metrics.capsuleHeight)

        return ZStack(alignment: .top) {
            // 1. Single persistent 6-Petal Metal Blossom surface locked to `envelope.blossomViewportSize`
            //    throughout forward & reverse morphs so `BlossomContour.fitScale` stays 1.0 (zero mini-pill compression).
            MeteredBlossomSurfaceView(
                audioMeter: state.audioMeter,
                flexCoordinator: flexCoordinator,
                mode: mode,
                isMuted: isMutedBlossom,
                isHovering: hoverCoordinator.isHovering,
                isPressed: isBlossomPressed,
                isVoiceDormant: state.isVoiceDormant,
                isCapsuleDormant: isCapsuleDormant,
                isPanelHidden: focusCoordinator.isPanelHidden,
                capsuleSize: activeCapsuleSize,
                blossomDiameter: ComposerPanelController.Metrics.orbCoreDiameter,
                reduceMotion: reduceMotion,
                isDarkAppearance: colorScheme == .dark
            )
            .frame(width: blossomViewportWidth, height: blossomViewportHeight)
            .frame(width: containerWidth, height: surfaceHeight, alignment: .center)
            .opacity(isBlossom ? 1.0 : 0.0)
            .shadow(
                color: palette.contactShadowColor.opacity(isBlossom ? 0.65 : 0.0),
                radius: 5,
                x: 0,
                y: 2
            )
            .allowsHitTesting(false)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.12)
                    : .easeInOut(duration: isBlossom ? 0.16 : 0.24),
                value: isBlossom
            )

            // 2. Visible primary interactive shell (`surfaceWidth x surfaceHeight`) with real localized
            //    deforming Liquid Glass capsule backdrop (`BlossomFlexContourShape`) behind crisp,
            //    undistorted foreground text & controls, plus top-left corner close button.
            ZStack(alignment: .topLeading) {
                ZStack {
                    ElasticCapsuleGlassBackdrop(
                        flexCoordinator: flexCoordinator,
                        capsuleSize: CGSize(width: surfaceWidth, height: surfaceHeight),
                        cornerRadius: 22,
                        focusRing: mode == .composing,
                        enabled: !isBlossom && !reduceMotion,
                        isNativeGlassHidden: ElasticCapsuleGlassLayout.shouldHideNativeGlass(
                            isBlossom: isBlossom,
                            isMorphTransitionActive: envelope != nil
                        )
                    )
                    .opacity(isBlossom ? 0.0 : 1.0)
                    .allowsHitTesting(false)
                    .animation(
                        reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.22),
                        value: isBlossom
                    )

                    foregroundContent(palette: palette)
                        .frame(width: surfaceWidth, height: surfaceHeight)
                }
                .frame(width: surfaceWidth, height: surfaceHeight)
                .scaleEffect((!reduceMotion && mode == .idleCapsule && isCapsulePressed) ? 0.975 : 1.0)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.68),
                    value: isCapsulePressed
                )

                SkydiveCornerCloseButton(
                    diameter: closeDiameter,
                    helpText: closeHelpText,
                    onHoverChanged: {
                        if mode != .composing {
                            hoverCoordinator.setSecondaryZone("close", hovering: $0)
                        }
                    }
                ) {
                    hoverCoordinator.reset()
                    if mode == .composing {
                        if !trimmedDraft.isEmpty || state.isVoiceActive || isBusy {
                            NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
                        } else {
                            NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
                            CollapsedOrbStyle.handleCloseTap(state: state)
                        }
                    } else {
                        CollapsedOrbStyle.handleCloseTap(state: state)
                    }
                }
                .offset(x: isBlossom ? -5 : -6, y: isBlossom ? -3 : -6)
                .opacity(showClose ? 1 : 0)
                .scaleEffect(reduceMotion ? 1.0 : (showClose ? 1.0 : 0.82))
                .allowsHitTesting(showClose)
                .animation(.easeOut(duration: 0.14), value: showClose)
            }
            .frame(width: surfaceWidth, height: surfaceHeight)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.84),
                value: surfaceWidth
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.84),
                value: surfaceHeight
            )

            // 3. Persistent one-shot submitted-text ink-dissolve overlay sized to full captured `sourceWidth`
            //    (`308–384pt`) inside the transition envelope so text never squeezes to `8pt` on Blossom morph.
            SubmittedInkOverlay(
                snapshot: inkSnapshot,
                font: .system(size: 13.5, weight: .regular),
                lineLimit: ComposerPanelController.Metrics.composingMaxLines,
                alignment: .leading,
                onComplete: { completedID in
                    focusCoordinator.clearSubmittedInk(id: completedID)
                }
            )
            .padding(.leading, 18)
            .padding(.trailing, 42)
            .frame(width: inkWidth, height: inkHeight, alignment: .leading)
        }
        .frame(width: containerWidth, height: containerHeight, alignment: .top)
    }

    @ViewBuilder
    private func foregroundContent(palette: GlassPalette) -> some View {
        switch mode {
        case .idleCapsule:
            idleCapsuleForeground(palette: palette)
        case .composing:
            composingCapsuleForeground(palette: palette)
        case .listeningBlossom, .workingBlossom:
            blossomInteractiveForeground(
                isWorking: mode == .workingBlossom,
                isMuted: mode == .listeningBlossom ? isMutedBlossom : false
            )
        }
    }

    // MARK: - State A Foreground: Idle Compact Capsule (`Control computer` + mic, 0 FPS)

    private func idleCapsuleForeground(palette: GlassPalette) -> some View {
        let showHoverFill = hoverCoordinator.isHovering

        return HStack(spacing: 8) {
            HUDDraggableTapArea(
                dragBridge: dragBridge,
                surfaceSize: CGSize(
                    width: max(1, ComposerPanelController.Metrics.idleCapsuleWidth - 64),
                    height: ComposerPanelController.Metrics.capsuleHeight
                ),
                onDragStarted: {
                    isCapsulePressed = false
                    hoverCoordinator.reset()
                },
                onPressChanged: { isCapsulePressed = $0 },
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
                        Circle().fill(showHoverFill ? palette.controlFill : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.90))
            .help("开启语音聆听 (\(state.voiceHotkeyLabel))")
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .onHover { hoverCoordinator.setZone("surface", hovering: $0) }
    }

    // MARK: - State B Foreground: Multi-line GrowingComposerEditor (`308..384pt x 44..4 lines`, 0 FPS)

    private func composingCapsuleForeground(palette: GlassPalette) -> some View {
        let placeholder = state.isVoiceActive ? "Talk or type" : "Control computer"

        return HStack(alignment: .bottom, spacing: 8) {
            GrowingComposerEditor(
                text: $state.composerText,
                placeholder: placeholder,
                minWidth: ComposerPanelController.Metrics.composingMinWidth,
                maxWidth: ComposerPanelController.Metrics.composingMaxWidth,
                singleLineHeight: ComposerPanelController.Metrics.capsuleHeight,
                maxLines: ComposerPanelController.Metrics.composingMaxLines,
                chromeHorizontalInset: ComposerPanelController.Metrics.composingChromeHorizontalInset,
                keepFocusAfterSubmit: state.keepFocusAfterSubmit,
                focusRequestToken: focusCoordinator.focusTick,
                onSubmit: { submitted in
                    submitComposerDraft(overrideText: submitted)
                },
                onEscape: {
                    onEscapeComposing()
                },
                onReleaseFocus: nil,
                onLayoutChange: { layout in
                    liveComposingLayout = layout
                    onLiveComposingLayoutChange(layout)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if !trimmedDraft.isEmpty {
                    Button {
                        submitComposerDraft(overrideText: onFlushLiveEditorText())
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(palette.accentBlue))
                            .contentShape(Circle())
                    }
                    .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.90))
                    .help("发送 (Enter · Shift+Enter 换行)")
                } else if state.isVoiceActive || isBusy {
                    MeteredSkydiveAudioDotsView(
                        audioMeter: state.audioMeter,
                        active: state.isVoiceActive && !state.isMuted
                    )
                    SkydiveStopCircleButton(
                        diameter: 26,
                        helpText: isBusy ? "中断任务 (双击 Esc)" : "停止聆听 (\(state.voiceHotkeyLabel))"
                    ) {
                        NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: false)
                        NativeHUDInteraction.handleStopButtonTap(state: state)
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
                    .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.90))
                    .help("开启语音聆听 (\(state.voiceHotkeyLabel))")
                }
            }
            .frame(height: ComposerPanelController.Metrics.capsuleHeight)
        }
        .padding(.leading, 18)
        .padding(.trailing, 9)
    }

    private func submitComposerDraft(overrideText: String? = nil) {
        let didSubmit: Bool
        if reduceMotion {
            didSubmit = NativeHUDInteraction.submitComposerText(state: state, overrideText: overrideText)
        } else {
            didSubmit = withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                NativeHUDInteraction.submitComposerText(state: state, overrideText: overrideText)
            }
        }
        if didSubmit && state.keepFocusAfterSubmit {
            focusCoordinator.requestFocus()
        }
    }

    // MARK: - State C & D Foreground: 68pt 6-Petal Blossom Hit Area + Muted Corner Cue

    private func blossomInteractiveForeground(isWorking: Bool, isMuted: Bool) -> some View {
        let hoverPresentation = BlossomHoverPresentation.resolve(
            isWorking: isWorking,
            isMuted: isMuted,
            hotkeyLabel: state.voiceHotkeyLabel
        )
        let mutedBadgeDiameter: CGFloat = max(18, round(ComposerPanelController.Metrics.orbCoreDiameter * 0.29))

        return ZStack(alignment: .bottomTrailing) {
            HUDDraggableTapArea(
                dragBridge: dragBridge,
                surfaceSize: CGSize(
                    width: ComposerPanelController.Metrics.orbCoreDiameter,
                    height: ComposerPanelController.Metrics.orbCoreDiameter
                ),
                onDragStarted: {
                    isBlossomPressed = false
                    hoverCoordinator.reset()
                },
                onPressChanged: { isBlossomPressed = $0 },
                onTap: { NativeHUDInteraction.handleOrbTap(state: state) }
            ) {
                Circle()
                    .fill(Color.clear)
                    .frame(
                        width: ComposerPanelController.Metrics.orbCoreDiameter,
                        height: ComposerPanelController.Metrics.orbCoreDiameter
                    )
                    .contentShape(Circle())
            }
            .help(hoverPresentation.helpText)
            .onHover { hoverCoordinator.setZone("blossom", hovering: $0) }

            if isMuted && !isWorking {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.18, green: 0.19, blue: 0.23).opacity(0.92))
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.82), lineWidth: 1.0)
                        )
                        .shadow(color: Color.black.opacity(0.28), radius: 3, y: 1)
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: max(9, mutedBadgeDiameter * 0.48), weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.42))
                }
                .frame(width: mutedBadgeDiameter, height: mutedBadgeDiameter)
                .offset(x: 2, y: 2)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
    }

    // MARK: - Auxiliary Micro-Pill (Temporary Error Notice Only)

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
            .skydiveLiquidGlass(
                cornerRadius: 14,
                tint: NSColor.systemRed.withAlphaComponent(0.10),
                interactive: true,
                includeShadow: false,
                lightweightNativeVeil: true
            )
            .shadow(
                color: palette.contactShadowColor,
                radius: ElasticCapsuleGlassLayout.errorPillShadowRadius,
                x: 0,
                y: ElasticCapsuleGlassLayout.errorPillShadowOffsetY
            )
        }
        .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.96))
        .help("点击关闭提示")
    }
}

/// Permanently click-through glass status pill beneath the 6-petal Blossom displaying ONLY the minimalist
/// state label (`Listening`, `Muted`, or concise real working task phrase) with exact trailing room reserved
/// for the separate tight interactive controls panel (`BlossomStatusControlsRootView`).
private struct BlossomStatusPillRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var coordinator: BlossomStatusPillCoordinator

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let presentation = coordinator.presentation
        let metrics = coordinator.metrics

        ZStack(alignment: .center) {
            Color.clear
            if presentation.isVisible {
                HStack(spacing: BlossomStatusPillLayout.textToControlsSpacing) {
                    Text(presentation.label)
                        .font(.system(size: BlossomStatusPillLayout.labelFontSize, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Color.clear
                        .frame(
                            width: metrics.controlsSize.width,
                            height: metrics.controlsSize.height
                        )
                }
                .padding(.leading, BlossomStatusPillLayout.leadingPadding)
                .padding(.trailing, BlossomStatusPillLayout.trailingPadding)
                .frame(width: metrics.pillSize.width, height: metrics.pillSize.height)
                .skydiveLiquidGlass(
                    cornerRadius: BlossomStatusPillLayout.pillHeight * 0.5,
                    clearStyle: false,
                    interactive: false,
                    includeShadow: false,
                    lightweightNativeVeil: true
                )
                .shadow(
                    color: palette.contactShadowColor,
                    radius: BlossomStatusPillLayout.pillShadowRadius,
                    x: 0,
                    y: BlossomStatusPillLayout.pillShadowOffsetY
                )
                .transition(.opacity)
            }
        }
        .padding(.horizontal, BlossomStatusPillLayout.panelPadX)
        .padding(.vertical, BlossomStatusPillLayout.panelPadY)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .animation(reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.14), value: presentation.isVisible)
        .allowsHitTesting(false)
    }
}

/// Tight zero-padding interactive control cluster hosting ONLY the always-visible Stop circle (and distinct
/// Unmute circle in Muted state) pixel-aligned inside the trailing slot of `BlossomStatusPillFloatingPanel`.
private struct BlossomStatusControlsRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var coordinator: BlossomStatusPillCoordinator
    let onUnmute: () -> Void
    let onStop: () -> Void

    @State private var hoveringUnmute = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let presentation = coordinator.presentation
        let diameter = BlossomStatusPillLayout.controlDiameter

        HStack(spacing: BlossomStatusPillLayout.controlsSpacing) {
            if presentation.showsUnmuteButton {
                Button(action: onUnmute) {
                    ZStack {
                        Circle()
                            .fill(hoveringUnmute ? palette.controlHoverFill : palette.controlFill)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.controlBorder, lineWidth: 0.85)
                            )
                            .frame(width: diameter, height: diameter)
                        Image(systemName: "mic.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accentBlue)
                    }
                    .scaleEffect(!reduceMotion && hoveringUnmute ? 1.07 : 1.0)
                    .contentShape(Circle())
                }
                .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.90))
                .onHover { h in
                    withAnimation(.easeOut(duration: 0.12)) { hoveringUnmute = h }
                }
                .help(presentation.unmuteHelpText ?? "取消静音")
            }

            if presentation.showsStopButton {
                SkydiveStopCircleButton(
                    diameter: diameter,
                    helpText: presentation.stopHelpText,
                    action: onStop
                )
            }
        }
        .frame(
            width: coordinator.metrics.controlsSize.width,
            height: coordinator.metrics.controlsSize.height,
            alignment: .trailing
        )
    }
}

/// SwiftUI `Shape` driven directly by `BlossomContour.flexedRoundedRectPoints(...)` so the
/// Liquid Glass capsule backdrop, optical veil, specular rim, and focus ring stretch and bend
/// locally along the pulled shoulder while foreground text and buttons stay 100% crisp and undistorted.
public struct BlossomFlexContourShape: Shape, Animatable {
    public var capsuleSize: CGSize
    public var cornerRadius: CGFloat
    public var pullPoint: SIMD2<Double>
    public var pullDisplacement: SIMD2<Double>

    public init(
        capsuleSize: CGSize,
        cornerRadius: CGFloat = 22,
        flex: BlossomFlexState = .zero
    ) {
        self.capsuleSize = capsuleSize
        self.cornerRadius = cornerRadius
        self.pullPoint = flex.pullPoint
        self.pullDisplacement = flex.pullDisplacement
    }

    public var flex: BlossomFlexState {
        BlossomFlexState(pullPoint: pullPoint, pullDisplacement: pullDisplacement)
    }

    public var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(pullDisplacement.x, pullDisplacement.y) }
        set { pullDisplacement = SIMD2(newValue.first, newValue.second) }
    }

    public func path(in rect: CGRect) -> Path {
        let targetSize = CGSize(
            width: max(1, capsuleSize.width),
            height: max(1, capsuleSize.height)
        )
        let activeFlex = flex
        if activeFlex.isZero {
            let centered = CGRect(
                x: rect.midX - targetSize.width * 0.5,
                y: rect.midY - targetSize.height * 0.5,
                width: targetSize.width,
                height: targetSize.height
            )
            let r = min(cornerRadius, min(targetSize.width, targetSize.height) * 0.5)
            return Path(roundedRect: centered, cornerRadius: r, style: .continuous)
        }

        let points = BlossomContour.flexedRoundedRectPoints(
            size: targetSize,
            cornerRadius: cornerRadius,
            flex: activeFlex
        )
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: rect.midX + CGFloat(first.x), y: rect.midY - CGFloat(first.y)))
        for pt in points.dropFirst() {
            path.addLine(to: CGPoint(x: rect.midX + CGFloat(pt.x), y: rect.midY - CGFloat(pt.y)))
        }
        path.closeSubpath()
        return path
    }
}

/// Pure layout & visibility contract for `ElasticCapsuleGlassBackdrop`'s backing AppKit `NSGlassEffectView`.
internal enum ElasticCapsuleGlassLayout {
    static let bleedPadding: CGFloat = 18
    static let capsuleGlassAccessibilityID = "skydive.composer.capsuleGlass"

    /// Bounded elevation shadows sized so even their full 3σ Gaussian tails stay strictly inside
    /// `ComposerPanelController.Metrics.padX / padTop / padBottom` (24pt), preventing any hard
    /// rectangular shadow clip on light backgrounds while preserving native glass lift.
    static let contactShadowRadius: CGFloat = 3.0
    static let contactShadowOffsetY: CGFloat = 1.5
    static let ambientShadowRadius: CGFloat = 5.5
    static let ambientShadowOffsetY: CGFloat = 2.0

    /// Tight contact shadow for the downward temporary error micro-pill inside the same 24pt-padded panel.
    static let errorPillShadowRadius: CGFloat = 4.0
    static let errorPillShadowOffsetY: CGFloat = 1.5

    /// Conservative 3σ Gaussian shadow reach (in points) for the Idle/Composing glass capsule.
    static var shadowHorizontalReach: CGFloat {
        max(contactShadowRadius, ambientShadowRadius) * 3.0
    }
    static var shadowTopReach: CGFloat {
        max(
            max(0, contactShadowRadius * 3.0 - contactShadowOffsetY),
            max(0, ambientShadowRadius * 3.0 - ambientShadowOffsetY)
        )
    }
    static var shadowBottomReach: CGFloat {
        max(
            contactShadowRadius * 3.0 + contactShadowOffsetY,
            ambientShadowRadius * 3.0 + ambientShadowOffsetY
        )
    }

    /// Conservative 3σ Gaussian shadow reach (in points) for the temporary error micro-pill.
    static var errorPillShadowHorizontalReach: CGFloat {
        errorPillShadowRadius * 3.0
    }
    static var errorPillShadowBottomReach: CGFloat {
        errorPillShadowRadius * 3.0 + errorPillShadowOffsetY
    }

    /// Always constrains the backing AppKit `NSGlassEffectView` strictly to `capsuleSize` (never inflated
    /// by `+bleedPadding`) so its WindowServer backdrop never bleeds outside the capsule, never desyncs
    /// from SwiftUI spring animations, and never mutates private `layer.mask` state.
    static func glassBackingSize(capsuleSize: CGSize) -> CGSize {
        CGSize(width: max(1, capsuleSize.width), height: max(1, capsuleSize.height))
    }

    /// Headroom for the SwiftUI-drawn flexing optical veil & specular stroke during drag shoulder flex.
    static func flexOverlaySize(capsuleSize: CGSize) -> CGSize {
        CGSize(
            width: max(1, capsuleSize.width) + bleedPadding * 2,
            height: max(1, capsuleSize.height) + bleedPadding * 2
        )
    }

    /// Explicitly hides the backing AppKit `NSGlassEffectView` once settled in Blossom mode
    /// (SwiftUI `.opacity(0)` alone does not guarantee WindowServer backdrop teardown on macOS 26/27).
    static func shouldHideNativeGlass(
        isBlossom: Bool,
        isMorphTransitionActive: Bool
    ) -> Bool {
        isBlossom && !isMorphTransitionActive
    }
}

/// Leaf view rendering the adaptive Liquid Glass capsule backdrop with `NSGlassEffectView` strictly
/// constrained to `capsuleSize`, while the SwiftUI optical veil, specular rim, and focus ring deform
/// locally via `BlossomFlexContourShape` inside transparent bleed headroom during Idle / Composing drags.
private struct ElasticCapsuleGlassBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var flexCoordinator: HUDFlexCoordinator
    let capsuleSize: CGSize
    let cornerRadius: CGFloat
    let focusRing: Bool
    let enabled: Bool
    let isNativeGlassHidden: Bool

    @State private var releaseAnchor: SIMD2<Double> = .zero

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let rawFlex = enabled ? flexCoordinator.targetFlex : .zero
        let effectiveFlex = enabled
            ? BlossomFlexState(
                pullPoint: rawFlex.isZero ? releaseAnchor : rawFlex.pullPoint,
                pullDisplacement: rawFlex.pullDisplacement
            )
            : .zero
        let shape = BlossomFlexContourShape(
            capsuleSize: capsuleSize,
            cornerRadius: cornerRadius,
            flex: effectiveFlex
        )
        let veilColors = SkydiveLiquidGlassModifier.resolvedVeilColors(
            isDark: palette.isDark,
            lightweightNativeVeil: true
        )
        let glassSize = ElasticCapsuleGlassLayout.glassBackingSize(capsuleSize: capsuleSize)
        let overlaySize = ElasticCapsuleGlassLayout.flexOverlaySize(capsuleSize: capsuleSize)

        ZStack {
            LiquidGlassBackground(
                cornerRadius: cornerRadius,
                tintColor: nil,
                clearStyle: false,
                interactive: true,
                isHidden: isNativeGlassHidden,
                accessibilityIdentifier: ElasticCapsuleGlassLayout.capsuleGlassAccessibilityID
            )
            .frame(width: glassSize.width, height: glassSize.height)
            .shadow(
                color: palette.contactShadowColor,
                radius: ElasticCapsuleGlassLayout.contactShadowRadius,
                x: 0,
                y: ElasticCapsuleGlassLayout.contactShadowOffsetY
            )
            .shadow(
                color: palette.ambientShadowColor,
                radius: ElasticCapsuleGlassLayout.ambientShadowRadius,
                x: 0,
                y: ElasticCapsuleGlassLayout.ambientShadowOffsetY
            )

            ZStack {
                shape
                    .fill(
                        LinearGradient(
                            colors: veilColors,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                shape
                    .stroke(
                        LinearGradient(
                            colors: focusRing
                                ? [palette.focusRing, palette.focusRing]
                                : [palette.rimTopLeading, palette.rimMid, Color.clear, palette.rimBottomTrailing],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: focusRing ? 2.1 : 0.95
                    )
            }
            .frame(width: overlaySize.width, height: overlaySize.height)
        }
        .frame(width: capsuleSize.width, height: capsuleSize.height, alignment: .center)
        .animation(
            enabled ? .spring(response: 0.28, dampingFraction: 0.56) : nil,
            value: effectiveFlex.pullDisplacement
        )
        .onChange(of: flexCoordinator.targetFlex) { _, next in
            if !next.isZero {
                releaseAnchor = next.pullPoint
            }
        }
    }
}

/// Leaf observer isolating high-frequency `AudioMeterModel` and `HUDFlexCoordinator` updates strictly
/// to `BlossomSurfaceView` so `ComposerRootView` and `AppState` observers are never invalidated.
private struct MeteredBlossomSurfaceView: View {
    @ObservedObject var audioMeter: AudioMeterModel
    @ObservedObject var flexCoordinator: HUDFlexCoordinator
    let mode: SkydiveHUDMode
    let isMuted: Bool
    let isHovering: Bool
    let isPressed: Bool
    let isVoiceDormant: Bool
    let isCapsuleDormant: Bool
    let isPanelHidden: Bool
    let capsuleSize: CGSize
    let blossomDiameter: CGFloat
    let reduceMotion: Bool
    let isDarkAppearance: Bool

    var body: some View {
        // Only feed Metal flex when the Metal Blossom surface is actually visible (`mode.isBlossomMode`);
        // settled capsules stay strictly dormant (0 FPS) and deform via `ElasticCapsuleGlassBackdrop`.
        let metalFlex = (mode.isBlossomMode && !reduceMotion && !isPanelHidden)
            ? flexCoordinator.targetFlex
            : .zero
        let surfaceState = ComposerBlossomStateBuilder.resolve(
            mode: mode,
            isMuted: isMuted,
            isHovering: isHovering,
            isPressed: isPressed,
            isVoiceDormant: isVoiceDormant,
            isCapsuleDormant: isCapsuleDormant,
            isPanelHidden: isPanelHidden,
            capsuleSize: capsuleSize,
            blossomDiameter: blossomDiameter,
            voiceLevel: audioMeter.audioRMS,
            reduceMotion: reduceMotion,
            isDarkAppearance: isDarkAppearance,
            flex: metalFlex
        )
        BlossomSurfaceView(state: surfaceState)
    }
}

/// Leaf observer isolating `AudioMeterModel` updates strictly to `SkydiveAudioDotsView`.
private struct MeteredSkydiveAudioDotsView: View {
    @ObservedObject var audioMeter: AudioMeterModel
    let active: Bool

    var body: some View {
        SkydiveAudioDotsView(
            audioLevel: audioMeter.audioRMS,
            active: active
        )
    }
}

/// Unified tap-vs-drag wrapper: clicks (<4pt travel) trigger `onTap` while drags smoothly reposition
/// the floating panel and feed damped pull anchor + velocity into `BlossomFlexState`.
private struct HUDDraggableTapArea<Content: View>: View {
    let dragBridge: HUDDragBridge
    let surfaceSize: CGSize
    let onDragStarted: () -> Void
    var onPressChanged: ((Bool) -> Void)? = nil
    let onTap: () -> Void
    @ViewBuilder let content: () -> Content

    @GestureState private var isGestureActive: Bool = false
    @State private var dragStartMouse: CGPoint? = nil
    @State private var lastDragMouse: CGPoint? = nil
    @State private var lastEventTime: CFTimeInterval? = nil
    @State private var dragStartOrigin: CGPoint? = nil
    @State private var grabPullPoint: SIMD2<Double> = .zero
    @State private var didExceedDragThreshold = false

    private func normalizedPullPoint(for localPoint: CGPoint) -> SIMD2<Double> {
        let w = max(1.0, Double(surfaceSize.width))
        let h = max(1.0, Double(surfaceSize.height))
        let nx = min(1.0, max(-1.0, (Double(localPoint.x) / w) * 2.0 - 1.0))
        let ny = min(1.0, max(-1.0, 1.0 - (Double(localPoint.y) / h) * 2.0))
        return SIMD2(nx, ny)
    }

    private func resetDragTrackingAndFlex() {
        let hadActiveTracking = (dragStartMouse != nil || didExceedDragThreshold)
        dragStartMouse = nil
        lastDragMouse = nil
        lastEventTime = nil
        dragStartOrigin = nil
        grabPullPoint = .zero
        didExceedDragThreshold = false
        onPressChanged?(false)
        if hadActiveTracking {
            dragBridge.onFlexCancel?()
        }
    }

    var body: some View {
        content()
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isGestureActive) { _, active, _ in
                        active = true
                    }
                    .onChanged { value in
                        let screenMouse = NSEvent.mouseLocation
                        let now = CACurrentMediaTime()
                        if dragStartMouse == nil {
                            dragStartMouse = screenMouse
                            lastDragMouse = screenMouse
                            lastEventTime = now
                            dragStartOrigin = dragBridge.originProvider?()
                            grabPullPoint = normalizedPullPoint(for: value.startLocation)
                            didExceedDragThreshold = false
                            onPressChanged?(true)
                        }
                        guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
                        let dx = screenMouse.x - startMouse.x
                        let dy = screenMouse.y - startMouse.y
                        let stepDx = screenMouse.x - (lastDragMouse?.x ?? screenMouse.x)
                        let stepDy = screenMouse.y - (lastDragMouse?.y ?? screenMouse.y)
                        let dt = now - (lastEventTime ?? now)
                        lastDragMouse = screenMouse
                        lastEventTime = now

                        if !didExceedDragThreshold && hypot(dx, dy) >= 4.0 {
                            didExceedDragThreshold = true
                            onPressChanged?(false)
                            onDragStarted()
                        }
                        if didExceedDragThreshold {
                            dragBridge.onDragOrigin?(CGPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
                            dragBridge.onDragFlex?(CGVector(dx: stepDx, dy: stepDy), grabPullPoint, dt)
                        } else if hypot(dx, dy) > 0.5 {
                            dragBridge.onPullOffset?(CGVector(dx: dx, dy: dy), grabPullPoint)
                        }
                    }
                    .onEnded { _ in
                        let wasDrag = didExceedDragThreshold
                        dragStartMouse = nil
                        lastDragMouse = nil
                        lastEventTime = nil
                        dragStartOrigin = nil
                        grabPullPoint = .zero
                        didExceedDragThreshold = false
                        onPressChanged?(false)
                        if wasDrag {
                            dragBridge.onDragEnd?()
                        } else {
                            dragBridge.onFlexCancel?()
                            onTap()
                        }
                    }
            )
            .onChange(of: isGestureActive) { wasActive, nowActive in
                if wasActive && !nowActive {
                    resetDragTrackingAndFlex()
                }
            }
            .onDisappear {
                resetDragTrackingAndFlex()
            }
    }
}
