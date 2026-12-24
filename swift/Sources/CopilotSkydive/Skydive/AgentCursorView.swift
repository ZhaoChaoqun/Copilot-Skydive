import AppKit
import Combine
import CoreGraphics
import QuartzCore
import SwiftUI

// MARK: - Non-Activating Click-Through Floating Panel

private final class AgentCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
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

/// Manages the floating, click-through agent cursor overlay with 0ms instant hotspot snap
/// and same-frame click press-scale bounce feedback.
@MainActor
public final class AgentCursorPanelController {
    internal static let panelSize = CGSize(width: 56, height: 64)
    private static let tipOffset = CGPoint(x: 14, y: 14)

    private let state: AppState
    private let motion: AgentCursorMotionModel
    private let panel: NSPanel
    private var cancellables: Set<AnyCancellable> = []

    private var isVisible: Bool = false
    private var currentTipPoint: CGPoint

    /// Reflects whether the floating agent cursor is currently visible (driven by `state.agentCursorVisible`).
    public var isPanelVisible: Bool { isVisible }
    internal var panelAlphaValue: CGFloat { panel.alphaValue }
    internal var panelFrameSize: CGSize { panel.frame.size }
    internal var panelFrameOrigin: NSPoint { panel.frame.origin }
    internal var panelForTesting: NSPanel { panel }
    internal var currentPressScale: CGFloat { motion.pressScale }
    internal var currentClickGlowOpacity: Double { motion.clickGlowOpacity }

    @MainActor
    public init(state: AppState) {
        self.state = state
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
        bindState()
    }

    deinit {
        let panelRef = panel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                panelRef.orderOut(nil)
            }
        }
    }

    @MainActor
    public func show() {
        isVisible = true
        let latestTarget = cgPointToAppKit(state.agentCursorTarget)
        currentTipPoint = latestTarget
        panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
        orderOverlayPanelFront(panel)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.0
            panel.animator().alphaValue = 1.0
        }
        panel.alphaValue = 1.0
    }

    @MainActor
    public func hide() {
        let wasVisible = isVisible
        isVisible = false
        motion.reset()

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

    // MARK: - Combine Bindings

    @MainActor
    private func bindState() {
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
                    self.hide()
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
}
