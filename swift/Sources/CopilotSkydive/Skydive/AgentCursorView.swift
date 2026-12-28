import AppKit
import Combine
import CoreGraphics
import QuartzCore
import SwiftUI

// MARK: - Non-Activating Click-Through Floating Panels

private final class AgentCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Non-activating, click-through static anchor panel pinned at the user's pre-takeover cursor location
/// while the floating virtual agent cursor is active.
public final class UserCursorAnchorPanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Thread-safe single-owner lease guarding a `SystemCursorVisibilityGuard` hide acquisition
/// so `AgentCursorPanelController.deinit` can release cleanly from any thread.
private final class CursorHideLease: @unchecked Sendable {
    private let lock = NSLock()
    private var _isHeld: Bool = false

    var isHeld: Bool {
        lock.withLock { _isHeld }
    }

    func acquireIfNotHeld() -> Bool {
        lock.withLock {
            guard !_isHeld else { return false }
            _isHeld = true
            return true
        }
    }

    func releaseIfHeld() -> Bool {
        lock.withLock {
            guard _isHeld else { return false }
            _isHeld = false
            return true
        }
    }
}

/// Thread-safe box holding active `NSEvent` monitor tokens so `deinit` can clean them up safely.
private final class EventMonitorTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var globalMonitor: Any?
    private var localMonitor: Any?

    func store(global: Any?, local: Any?) -> (oldGlobal: Any?, oldLocal: Any?) {
        lock.withLock {
            let old = (globalMonitor, localMonitor)
            globalMonitor = global
            localMonitor = local
            return old
        }
    }

    func takeAll() -> (global: Any?, local: Any?) {
        lock.withLock {
            let tokens = (globalMonitor, localMonitor)
            globalMonitor = nil
            localMonitor = nil
            return tokens
        }
    }
}

// MARK: - Standard macOS Black-with-White-Outline User Cursor Anchor Shape

/// Standard macOS pointer arrow silhouette with its tip vertex pinned precisely at `(0, 0)`
/// so `UserCursorAnchorPanel` aligns subpixel-accurately with the user's pre-takeover hardware cursor.
public struct StandardMacCursorArrowShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: 0.0, y: 0.0))
        path.addLine(to: CGPoint(x: 0.0, y: h * 0.785))
        path.addLine(to: CGPoint(x: w * 0.275, y: h * 0.625))
        path.addLine(to: CGPoint(x: w * 0.455, y: h * 0.960))
        path.addLine(to: CGPoint(x: w * 0.625, y: h * 0.885))
        path.addLine(to: CGPoint(x: w * 0.445, y: h * 0.560))
        path.addLine(to: CGPoint(x: w * 0.865, y: h * 0.560))
        path.closeSubpath()
        return path
    }
}

/// Lightweight static macOS black-with-white-outline pointer arrow rendered by `UserCursorAnchorPanel`.
public struct UserCursorAnchorArrowView: View {
    public var width: CGFloat
    public var height: CGFloat

    public init(width: CGFloat = 15, height: CGFloat = 22) {
        self.width = width
        self.height = height
    }

    public var body: some View {
        ZStack {
            StandardMacCursorArrowShape()
                .stroke(
                    Color.white,
                    style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                )
                .shadow(color: Color.black.opacity(0.32), radius: 1.8, x: 0, y: 1.0)

            StandardMacCursorArrowShape()
                .fill(Color.black)
        }
        .frame(width: width, height: height)
    }
}

private struct UserCursorAnchorContentView: View {
    let tipOffset: CGPoint
    let panelSize: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            UserCursorAnchorArrowView()
                .padding(.leading, tipOffset.x)
                .padding(.top, tipOffset.y)
        }
        .frame(width: panelSize.width, height: panelSize.height, alignment: .topLeading)
        .background(Color.clear)
    }
}

// MARK: - Cursor Frame & Motion (Original Skydive Alignment)

public struct SkydiveCursorFrame: Equatable, Sendable {
    public var position: CGPoint
    public var angleDegrees: Double
    public var isVisible: Bool

    public init(position: CGPoint = .zero, angleDegrees: Double = 0.0, isVisible: Bool = false) {
        self.position = position
        self.angleDegrees = min(360.0, max(-360.0, angleDegrees))
        self.isVisible = isVisible
    }
}

public enum SkydiveCursorMotion {
    public static func clampedAngle(_ degrees: Double) -> Double {
        min(360.0, max(-360.0, degrees))
    }
}

// MARK: - Click Press-Scale Bounce & Angle State

@MainActor
private final class AgentCursorMotionModel: ObservableObject {
    static let pressedScale: CGFloat = 0.82
    static let restScale: CGFloat = 1.0
    static let releaseDelayNs: UInt64 = 35_000_000

    @Published private(set) var pressScale: CGFloat = AgentCursorMotionModel.restScale
    @Published private(set) var clickGlowOpacity: Double = 0.0
    @Published var angleDegrees: Double = 0.0

    private var bounceTask: Task<Void, Never>?

    func triggerClickBounce() {
        bounceTask?.cancel()
        // Instant down-press on the exact click frame; rebounds elastically in ~130ms
        pressScale = Self.pressedScale
        clickGlowOpacity = 0.90

        bounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.releaseDelayNs)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.spring(response: 0.13, dampingFraction: 0.58)) {
                self.pressScale = Self.restScale
                self.clickGlowOpacity = 0.0
            }
        }
    }

    func setAngle(_ degrees: Double) {
        let clamped = SkydiveCursorMotion.clampedAngle(degrees)
        withAnimation(.easeOut(duration: 0.14)) {
            angleDegrees = clamped
        }
    }

    func reset() {
        bounceTask?.cancel()
        bounceTask = nil
        if pressScale != Self.restScale {
            pressScale = Self.restScale
        }
        if clickGlowOpacity != 0.0 {
            clickGlowOpacity = 0.0
        }
        if angleDegrees != 0.0 {
            angleDegrees = 0.0
        }
    }
}

// MARK: - SwiftUI Cursor Overlay View

public struct SkydiveCursorView: View {
    public let angleDegrees: Double
    public let pressScale: CGFloat
    public let clickGlowOpacity: Double

    public init(angleDegrees: Double = 0.0, pressScale: CGFloat = 1.0, clickGlowOpacity: Double = 0.0) {
        self.angleDegrees = SkydiveCursorMotion.clampedAngle(angleDegrees)
        self.pressScale = pressScale
        self.clickGlowOpacity = clickGlowOpacity
    }

    public var body: some View {
        SkydiveBluePointerArrowView(
            width: 22,
            height: 26,
            clickGlowOpacity: clickGlowOpacity
        )
        .scaleEffect(pressScale, anchor: .topLeading)
        .rotationEffect(.degrees(angleDegrees), anchor: .topLeading)
    }
}

private struct AgentCursorContentView: View {
    @ObservedObject var motion: AgentCursorMotionModel
    let tipOffset: CGPoint
    let panelSize: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Angled luminous macOS-native glass pointer arrow with exact (0, 0) hotspot at tipOffset
            SkydiveCursorView(
                angleDegrees: motion.angleDegrees,
                pressScale: motion.pressScale,
                clickGlowOpacity: motion.clickGlowOpacity
            )
            .padding(.leading, tipOffset.x)
            .padding(.top, tipOffset.y)
        }
        .frame(width: panelSize.width, height: panelSize.height, alignment: .topLeading)
        .background(Color.clear)
    }
}

// MARK: - Public AgentCursorPanelController

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool

    init(_ initialValue: Bool) {
        self._value = initialValue
    }

    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Manages the floating, click-through agent cursor overlay with 0ms instant hotspot snap,
/// same-frame click press-scale bounce feedback, balanced macOS hardware cursor hiding,
/// and a static `UserCursorAnchorPanel` pinned at the user's pre-takeover cursor location.
@MainActor
public final class AgentCursorPanelController {
    internal static let panelSize = CGSize(width: 56, height: 64)
    private static let tipOffset = CGPoint(x: 14, y: 14)

    internal static let anchorPanelSize = CGSize(width: 28, height: 40)
    internal static let anchorTipOffset = CGPoint(x: 5, y: 5)

    private let state: AppState
    private let motion: AgentCursorMotionModel
    private let panel: NSPanel
    private let anchorPanel: UserCursorAnchorPanel
    private let visibilityGuard: SystemCursorVisibilityGuard
    private let physicalMonitor: PhysicalInputMonitor
    private let ownWindowRegistry: SkydiveOwnWindowRegistry
    private let isTextComposingBox: AtomicBoolBox
    private let windowNumberAtPointProvider: @MainActor (CGPoint) -> Int
    private let cursorLocationProvider: @MainActor () -> CGPoint
    private let warpHardwareCursor: @MainActor (CGPoint) -> Void
    private let onPhysicalTakeover: (@MainActor () -> Void)?
    private let hideLease = CursorHideLease()
    private let monitorTokens = EventMonitorTokenBox()
    private var cancellables: Set<AnyCancellable> = []

    private var isVisible: Bool = false
    private var isAnchorVisible: Bool = false
    private var currentTipPoint: CGPoint
    public private(set) var savedUserCursorPoint: CGPoint? = nil

    /// Reflects whether the floating agent cursor is currently visible (driven by `state.agentCursorVisible`).
    public var isPanelVisible: Bool { isVisible }
    /// Reflects whether the static black user-cursor anchor overlay is currently visible.
    public var isAnchorPanelVisible: Bool { isAnchorVisible }
    internal var panelAlphaValue: CGFloat { panel.alphaValue }
    internal var panelFrameSize: CGSize { panel.frame.size }
    internal var panelFrameOrigin: NSPoint { panel.frame.origin }
    internal var panelForTesting: NSPanel { panel }
    internal var anchorPanelForTesting: NSPanel { anchorPanel }
    internal var anchorPanelAlphaValue: CGFloat { anchorPanel.alphaValue }
    internal var anchorPanelFrameSize: CGSize { anchorPanel.frame.size }
    internal var anchorPanelFrameOrigin: NSPoint { anchorPanel.frame.origin }
    internal var currentPressScale: CGFloat { motion.pressScale }
    internal var currentClickGlowOpacity: Double { motion.clickGlowOpacity }

    @MainActor
    public init(
        state: AppState,
        visibilityGuard: SystemCursorVisibilityGuard = .shared,
        physicalMonitor: PhysicalInputMonitor = .shared,
        ownWindowRegistry: SkydiveOwnWindowRegistry? = nil,
        windowNumberAtPointProvider: (@MainActor (CGPoint) -> Int)? = nil,
        cursorLocationProvider: @escaping @MainActor () -> CGPoint = { VirtualInput.currentCursor() },
        warpHardwareCursor: (@MainActor (CGPoint) -> Void)? = nil,
        onPhysicalTakeover: (@MainActor () -> Void)? = nil
    ) {
        self.state = state
        self.visibilityGuard = visibilityGuard
        self.physicalMonitor = physicalMonitor
        self.ownWindowRegistry = ownWindowRegistry ?? physicalMonitor.ownWindowRegistry
        self.isTextComposingBox = AtomicBoolBox(state.isTextComposing)
        self.windowNumberAtPointProvider = windowNumberAtPointProvider ?? { cgPoint in
            guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return 0 }
            let appKitPoint = cgPointToAppKit(cgPoint)
            return NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0)
        }
        self.cursorLocationProvider = cursorLocationProvider
        self.warpHardwareCursor = warpHardwareCursor ?? { point in
            VirtualInput.warpHardwareCursorPositionWithoutEvent(to: point)
        }
        self.onPhysicalTakeover = onPhysicalTakeover

        let motion = AgentCursorMotionModel()
        self.motion = motion

        let initialTip = cgPointToAppKit(state.agentCursorTarget)
        self.currentTipPoint = initialTip

        let initialOrigin = Self.panelOrigin(forAppKitTip: initialTip)
        let panel = AgentCursorPanel(
            contentRect: NSRect(origin: initialOrigin, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = nil
        panel.level = resolveOverlayWindowLevel(.screenSaver)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0.0
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        applyOverlaySharingType(to: panel)

        let rootView = AgentCursorContentView(
            motion: motion,
            tipOffset: Self.tipOffset,
            panelSize: Self.panelSize
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: Self.panelSize)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
        self.panel = panel

        let anchorLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        let anchorPanel = UserCursorAnchorPanel(
            contentRect: NSRect(origin: Self.anchorPanelOrigin(forAppKitTip: initialTip), size: Self.anchorPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        anchorPanel.appearance = nil
        anchorPanel.level = resolveOverlayWindowLevel(anchorLevel)
        anchorPanel.isOpaque = false
        anchorPanel.backgroundColor = .clear
        anchorPanel.hasShadow = false
        anchorPanel.ignoresMouseEvents = true
        anchorPanel.hidesOnDeactivate = false
        anchorPanel.isReleasedWhenClosed = false
        anchorPanel.alphaValue = 0.0
        anchorPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        applyOverlaySharingType(to: anchorPanel)

        let anchorRootView = UserCursorAnchorContentView(
            tipOffset: Self.anchorTipOffset,
            panelSize: Self.anchorPanelSize
        )
        let anchorHostingView = NSHostingView(rootView: anchorRootView)
        anchorHostingView.sizingOptions = []
        anchorHostingView.frame = NSRect(origin: .zero, size: Self.anchorPanelSize)
        anchorHostingView.wantsLayer = true
        anchorHostingView.layer?.backgroundColor = NSColor.clear.cgColor
        anchorPanel.contentView = anchorHostingView
        self.anchorPanel = anchorPanel

        bindState()
    }

    deinit {
        let shouldReleaseHide = hideLease.releaseIfHeld()
        let guardRef = visibilityGuard
        let tokens = monitorTokens.takeAll()
        let panelRef = panel
        let anchorPanelRef = anchorPanel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if shouldReleaseHide { guardRef.releaseHidden() }
                if let g = tokens.global { NSEvent.removeMonitor(g) }
                if let l = tokens.local { NSEvent.removeMonitor(l) }
                anchorPanelRef.orderOut(nil)
                panelRef.orderOut(nil)
            }
        } else {
            DispatchQueue.main.async {
                if shouldReleaseHide { guardRef.releaseHidden() }
                if let g = tokens.global { NSEvent.removeMonitor(g) }
                if let l = tokens.local { NSEvent.removeMonitor(l) }
                anchorPanelRef.orderOut(nil)
                panelRef.orderOut(nil)
            }
        }
    }

    @MainActor
    public func show() {
        let wasVisible = isVisible
        isVisible = true

        if !wasVisible && !state.isDemoMode {
            let anchorCGPoint = state.savedUserCursorPoint ?? cursorLocationProvider()
            savedUserCursorPoint = anchorCGPoint
            state.savedUserCursorPoint = anchorCGPoint
            physicalMonitor.setBaselineCursorPoint(anchorCGPoint)

            if hideLease.acquireIfNotHeld() {
                visibilityGuard.acquireHidden()
            }

            let anchorAppKitTip = cgPointToAppKit(anchorCGPoint)
            anchorPanel.setFrameOrigin(Self.anchorPanelOrigin(forAppKitTip: anchorAppKitTip))
            applyOverlaySharingType(to: anchorPanel)
            orderOverlayPanelFront(anchorPanel)
            anchorPanel.alphaValue = 1.0
            isAnchorVisible = true

            installPhysicalMouseMonitorsIfLive()
        }

        let latestTarget = cgPointToAppKit(state.agentCursorTarget)
        currentTipPoint = latestTarget
        panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
        applyOverlaySharingType(to: panel)
        orderOverlayPanelFront(panel)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.0
            panel.animator().alphaValue = 1.0
        }
        panel.alphaValue = 1.0
    }

    @MainActor
    public func hide(physicalTakeover: Bool = false) {
        let wasVisible = isVisible
        let restorePoint = savedUserCursorPoint
        isVisible = false
        savedUserCursorPoint = nil
        state.savedUserCursorPoint = nil
        motion.reset()
        removePhysicalMouseMonitors()

        // Normal turn end: warp hardware cursor back to the user's pre-takeover point WHILE still hidden,
        // notifying PhysicalInputMonitor first so the restore warp is never mistaken for user input.
        if wasVisible, !physicalTakeover, let restorePoint {
            physicalMonitor.recordProgrammaticWarp(to: restorePoint)
            warpHardwareCursor(restorePoint)
        }

        dismissAnchorPanelImmediately()

        if hideLease.releaseIfHeld() {
            visibilityGuard.releaseHidden()
        }

        guard wasVisible || panel.isVisible else {
            panel.alphaValue = 0.0
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isVisible else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    /// Immediately dismisses both virtual agent cursor and user-cursor anchor on physical user takeover
    /// and restores hardware cursor visibility at the user's current physical location without warping back.
    @MainActor
    public func handlePhysicalTakeover() {
        guard isVisible || isAnchorVisible || hideLease.isHeld else { return }
        hide(physicalTakeover: true)
        state.agentCursorDismissPhysicalTakeover = true
        if state.agentCursorVisible {
            state.agentCursorVisible = false
        }
        state.agentCursorDismissPhysicalTakeover = false
        onPhysicalTakeover?()
    }

    /// Synchronous, animation-free cleanup invoked during app termination so the host cursor
    /// is never left hidden under any shutdown path.
    @MainActor
    public func forceCleanupForTermination() {
        isVisible = false
        savedUserCursorPoint = nil
        state.savedUserCursorPoint = nil
        motion.reset()
        removePhysicalMouseMonitors()
        dismissAnchorPanelImmediately()
        panel.alphaValue = 0.0
        panel.orderOut(nil)
        if hideLease.releaseIfHeld() {
            visibilityGuard.releaseHidden()
        }
        visibilityGuard.forceShowAll()
    }

    @MainActor
    private func dismissAnchorPanelImmediately() {
        isAnchorVisible = false
        anchorPanel.alphaValue = 0.0
        anchorPanel.orderOut(nil)
    }

    /// Returns `true` when an observed mouse event targets one of Copilot Skydive's own interactive
    /// auxiliary windows (by positive `resolvedWindowNumber` or visible CG screen rect) or occurs
    /// while inline text composing is active.
    @MainActor
    internal func shouldIgnoreMouseEventForTakeover(
        resolvedWindowNumber: Int,
        at cgPoint: CGPoint
    ) -> Bool {
        if isTextComposingBox.value || state.isTextComposing { return true }
        return ownWindowRegistry.isOwnWindowEvent(
            windowNumber: resolvedWindowNumber > 0 ? resolvedWindowNumber : nil,
            at: cgPoint
        )
    }

    @MainActor
    @discardableResult
    internal func handleObservedLocalMouseEvent(
        at cgPoint: CGPoint,
        isMouseButtonDown: Bool,
        isSyntheticEvent: Bool,
        deltaX: CGFloat = 0.0,
        deltaY: CGFloat = 0.0,
        windowNumber: Int,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        if isTextComposingBox.value || state.isTextComposing { return false }
        let resolvedWindowNumber = windowNumber > 0 ? windowNumber : windowNumberAtPointProvider(cgPoint)
        guard !shouldIgnoreMouseEventForTakeover(resolvedWindowNumber: resolvedWindowNumber, at: cgPoint) else {
            return false
        }
        if physicalMonitor.recordObservedMouseEvent(
            at: cgPoint,
            isMouseButtonDown: isMouseButtonDown,
            timestamp: timestamp,
            isSyntheticEvent: isSyntheticEvent,
            deltaX: deltaX,
            deltaY: deltaY,
            targetWindowNumber: resolvedWindowNumber > 0 ? resolvedWindowNumber : nil
        ) {
            handlePhysicalTakeover()
            return true
        }
        return false
    }

    @MainActor
    @discardableResult
    internal func handleObservedGlobalMouseEvent(
        at cgPoint: CGPoint,
        isMouseButtonDown: Bool,
        isSyntheticEvent: Bool,
        deltaX: CGFloat = 0.0,
        deltaY: CGFloat = 0.0,
        windowNumber: Int = 0,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        if isTextComposingBox.value || state.isTextComposing { return false }
        let effectiveWindowNumber = windowNumber > 0 ? windowNumber : windowNumberAtPointProvider(cgPoint)
        guard !shouldIgnoreMouseEventForTakeover(resolvedWindowNumber: effectiveWindowNumber, at: cgPoint) else {
            return false
        }
        if physicalMonitor.recordObservedMouseEvent(
            at: cgPoint,
            isMouseButtonDown: isMouseButtonDown,
            timestamp: timestamp,
            isSyntheticEvent: isSyntheticEvent,
            deltaX: deltaX,
            deltaY: deltaY,
            targetWindowNumber: effectiveWindowNumber > 0 ? effectiveWindowNumber : nil
        ) {
            handlePhysicalTakeover()
            return true
        }
        return false
    }

    @MainActor
    private func installPhysicalMouseMonitorsIfLive() {
        guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .leftMouseDragged,
            .rightMouseDragged
        ]
        let monitor = physicalMonitor
        let registry = ownWindowRegistry
        let composingBox = isTextComposingBox

        let extractMouseInfo: (NSEvent) -> (
            cgPoint: CGPoint,
            isButtonDown: Bool,
            isSynthetic: Bool,
            deltaX: CGFloat,
            deltaY: CGFloat,
            windowNumber: Int
        ) = { event in
            let cgEvent = event.cgEvent
            let isSynthetic = cgEvent?.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData
            let isButtonDown = (event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown)
            let cgPoint = cgEvent?.location ?? VirtualInput.currentCursor()
            let deltaX: CGFloat = event.deltaX != 0
                ? event.deltaX
                : CGFloat(cgEvent?.getDoubleValueField(.mouseEventDeltaX) ?? 0)
            let deltaY: CGFloat = event.deltaY != 0
                ? event.deltaY
                : CGFloat(cgEvent?.getDoubleValueField(.mouseEventDeltaY) ?? 0)
            let resolvedWindowNumber: Int = {
                if let winNum = event.window?.windowNumber, winNum > 0 { return winNum }
                return event.windowNumber
            }()
            return (cgPoint, isButtonDown, isSynthetic, deltaX, deltaY, resolvedWindowNumber)
        }

        let globalToken = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let info = extractMouseInfo(event)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.handleObservedGlobalMouseEvent(
                        at: info.cgPoint,
                        isMouseButtonDown: info.isButtonDown,
                        isSyntheticEvent: info.isSynthetic,
                        deltaX: info.deltaX,
                        deltaY: info.deltaY,
                        windowNumber: info.windowNumber
                    )
                }
                return
            }
            if composingBox.value || registry.isOwnWindowEvent(
                windowNumber: info.windowNumber > 0 ? info.windowNumber : nil,
                at: info.cgPoint
            ) {
                return
            }
            if monitor.recordObservedMouseEvent(
                at: info.cgPoint,
                isMouseButtonDown: info.isButtonDown,
                isSyntheticEvent: info.isSynthetic,
                deltaX: info.deltaX,
                deltaY: info.deltaY,
                targetWindowNumber: info.windowNumber > 0 ? info.windowNumber : nil
            ) {
                Task { @MainActor [weak self] in
                    self?.handlePhysicalTakeover()
                }
            }
        }
        let localToken = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            let info = extractMouseInfo(event)
            MainActor.assumeIsolated {
                _ = self.handleObservedLocalMouseEvent(
                    at: info.cgPoint,
                    isMouseButtonDown: info.isButtonDown,
                    isSyntheticEvent: info.isSynthetic,
                    deltaX: info.deltaX,
                    deltaY: info.deltaY,
                    windowNumber: info.windowNumber
                )
            }
            return event
        }

        let old = monitorTokens.store(global: globalToken, local: localToken)
        if let g = old.oldGlobal { NSEvent.removeMonitor(g) }
        if let l = old.oldLocal { NSEvent.removeMonitor(l) }
    }

    @MainActor
    private func removePhysicalMouseMonitors() {
        let tokens = monitorTokens.takeAll()
        if let g = tokens.global { NSEvent.removeMonitor(g) }
        if let l = tokens.local { NSEvent.removeMonitor(l) }
    }

    /// Safely releases hidden system cursor state when macOS wakes from sleep so the user is never
    /// stranded with an invisible pointer after sleep/wake WindowServer resets.
    @MainActor
    internal func handleDidWakeNotification() {
        guard isVisible || isAnchorVisible || hideLease.isHeld || visibilityGuard.isHidden else { return }
        hide(physicalTakeover: true)
        state.agentCursorDismissPhysicalTakeover = true
        if state.agentCursorVisible {
            state.agentCursorVisible = false
        }
        state.agentCursorDismissPhysicalTakeover = false
        visibilityGuard.forceShowAll()
    }

    /// Re-synchronizes overlay origins when display topology changes while active, or safely releases
    /// hidden cursor state if the anchor's display disconnected.
    @MainActor
    internal func handleScreenParametersDidChange() {
        guard isVisible else {
            if hideLease.releaseIfHeld() {
                visibilityGuard.releaseHidden()
            }
            return
        }

        let agentAppKitTip = cgPointToAppKit(state.agentCursorTarget)
        currentTipPoint = agentAppKitTip
        panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: agentAppKitTip))

        if let anchorCGPoint = savedUserCursorPoint {
            let anchorAppKitTip = cgPointToAppKit(anchorCGPoint)
            let anchorOnOnlineScreen = NSScreen.screens.contains { $0.frame.contains(anchorAppKitTip) }
            if anchorOnOnlineScreen {
                anchorPanel.setFrameOrigin(Self.anchorPanelOrigin(forAppKitTip: anchorAppKitTip))
            } else {
                hide(physicalTakeover: true)
                state.agentCursorDismissPhysicalTakeover = true
                if state.agentCursorVisible {
                    state.agentCursorVisible = false
                }
                state.agentCursorDismissPhysicalTakeover = false
                visibilityGuard.forceShowAll()
            }
        }
    }

    // MARK: - Combine Bindings

    @MainActor
    private func bindState() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleDidWakeNotification()
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenParametersDidChange()
            }
            .store(in: &cancellables)
        state.$isTextComposing
            .removeDuplicates()
            .sink { [weak self] composing in
                self?.isTextComposingBox.value = composing
            }
            .store(in: &cancellables)

        state.$agentCursorTarget
            .sink { [weak self] cgTarget in
                guard let self else { return }
                let appKitTarget = cgPointToAppKit(cgTarget)
                self.currentTipPoint = appKitTarget
                self.panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: appKitTarget))
            }
            .store(in: &cancellables)

        state.$agentCursorAngleDegrees
            .removeDuplicates()
            .sink { [weak self] angle in
                self?.motion.setAngle(angle)
            }
            .store(in: &cancellables)

        state.$agentCursorClickPulse
            .dropFirst()
            .sink { [weak self] _ in
                self?.motion.triggerClickBounce()
            }
            .store(in: &cancellables)

        state.$agentCursorVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                guard let self else { return }
                if visible {
                    self.show()
                } else {
                    let takeover = self.state.agentCursorDismissPhysicalTakeover
                        || self.physicalMonitor.isPhysicalTakeover
                        || self.physicalMonitor.isInterrupted()
                    self.state.agentCursorDismissPhysicalTakeover = false
                    self.hide(physicalTakeover: takeover)
                }
            }
            .store(in: &cancellables)
    }

    /// Computes AppKit bottom-left panel origin so the arrow tip at `tipOffset` from top-left
    /// lands precisely on `appKitTip`.
    internal static func panelOrigin(forAppKitTip appKitTip: CGPoint) -> NSPoint {
        NSPoint(
            x: appKitTip.x - tipOffset.x,
            y: appKitTip.y - (panelSize.height - tipOffset.y)
        )
    }

    /// Computes AppKit bottom-left origin for `UserCursorAnchorPanel` so the static black arrow tip
    /// at `anchorTipOffset` from top-left lands precisely on `appKitTip`.
    internal static func anchorPanelOrigin(forAppKitTip appKitTip: CGPoint) -> NSPoint {
        NSPoint(
            x: appKitTip.x - anchorTipOffset.x,
            y: appKitTip.y - (anchorPanelSize.height - anchorTipOffset.y)
        )
    }
}
