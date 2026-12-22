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

// MARK: - Custom Luminous macOS-Native Glass Pointer Shape

private struct AgentPointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        // Tip vertex sits precisely at (0, 0) so hotspot math is subpixel-exact.
        path.move(to: CGPoint(x: 0.0, y: 0.0))
        path.addLine(to: CGPoint(x: w * 0.055, y: h * 0.805))
        path.addLine(to: CGPoint(x: w * 0.305, y: h * 0.625))
        path.addLine(to: CGPoint(x: w * 0.485, y: h * 0.955))
        path.addQuadCurve(
            to: CGPoint(x: w * 0.655, y: h * 0.880),
            control: CGPoint(x: w * 0.585, y: h * 0.975)
        )
        path.addLine(to: CGPoint(x: w * 0.480, y: h * 0.555))
        path.addLine(to: CGPoint(x: w * 0.895, y: h * 0.505))
        path.closeSubpath()
        return path
    }
}

// MARK: - Click Press-Scale Bounce State

@MainActor
private final class AgentCursorMotionModel: ObservableObject {
    static let pressedScale: CGFloat = 0.82
    static let restScale: CGFloat = 1.0
    static let releaseDelayNs: UInt64 = 35_000_000

    @Published private(set) var pressScale: CGFloat = AgentCursorMotionModel.restScale
    @Published private(set) var clickGlowOpacity: Double = 0.0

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

    func reset() {
        bounceTask?.cancel()
        bounceTask = nil
        if pressScale != Self.restScale {
            pressScale = Self.restScale
        }
        if clickGlowOpacity != 0.0 {
            clickGlowOpacity = 0.0
        }
    }
}

// MARK: - SwiftUI Cursor Overlay View

private struct AgentCursorContentView: View {
    @ObservedObject var motion: AgentCursorMotionModel
    let tipOffset: CGPoint
    let panelSize: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Angled luminous macOS-native glass pointer arrow with exact (0, 0) hotspot at tipOffset
            pointerArrow
                .padding(.leading, tipOffset.x)
                .padding(.top, tipOffset.y)
        }
        .frame(width: panelSize.width, height: panelSize.height, alignment: .topLeading)
        .background(Color.clear)
    }

    private var pointerArrow: some View {
        let arrowGradient = LinearGradient(
            stops: [
                .init(color: Color(red: 0.06, green: 0.28, blue: 0.80), location: 0.00),
                .init(color: Color(red: 0.14, green: 0.64, blue: 0.98), location: 0.52),
                .init(color: Color(red: 0.86, green: 0.97, blue: 1.00), location: 1.00)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        let glassSheen = LinearGradient(
            colors: [
                Color.white.opacity(0.46),
                Color.white.opacity(0.08),
                Color.clear
            ],
            startPoint: .topLeading,
            endPoint: .center
        )

        return ZStack {
            // Subtle outer dark contrast halo so pointer stays razor-sharp on bright white Light Mode windows
            AgentPointerArrowShape()
                .stroke(
                    Color.black.opacity(0.28),
                    style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
                )

            // Luminous deep-azure -> sky-cyan -> ice-white body fill with specular glass sheen
            AgentPointerArrowShape()
                .fill(arrowGradient)
                .overlay(
                    AgentPointerArrowShape()
                        .fill(glassSheen)
                )
                .overlay(
                    // Crisp white specular inner stroke
                    AgentPointerArrowShape()
                        .stroke(
                            Color.white.opacity(0.96),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                        )
                )
        }
        .frame(width: 22, height: 26)
        .scaleEffect(motion.pressScale, anchor: .topLeading)
        .shadow(color: Color.black.opacity(0.26), radius: 2.5, x: 0, y: 1.5)
        .shadow(color: Color.black.opacity(0.20), radius: 7, x: 0, y: 4)
        .shadow(
            color: Color(red: 0.14, green: 0.68, blue: 0.98).opacity(0.28 + motion.clickGlowOpacity * 0.44),
            radius: 6 + CGFloat(motion.clickGlowOpacity) * 4,
            x: 0,
            y: 1
        )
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
        panel.level = .screenSaver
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

    @MainActor
    public func show() {
        isVisible = true
        let latestTarget = cgPointToAppKit(state.agentCursorTarget)
        currentTipPoint = latestTarget
        panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
        panel.orderFrontRegardless()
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
