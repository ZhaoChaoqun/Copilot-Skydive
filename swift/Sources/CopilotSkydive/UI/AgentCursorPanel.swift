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

// MARK: - Velocity-Driven Pointer Tilt State

@MainActor
private final class AgentCursorMotionModel: ObservableObject {
    @Published var tiltDegrees: Double = 0.0

    func updateTilt(_ degrees: Double) {
        if abs(degrees - tiltDegrees) > 0.12 {
            tiltDegrees = degrees
        }
    }

    func reset() {
        if tiltDegrees != 0.0 {
            tiltDegrees = 0.0
        }
    }
}

// MARK: - SwiftUI Cursor Overlay View

private struct AgentCursorContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    @ObservedObject var motion: AgentCursorMotionModel
    let tipOffset: CGPoint
    let panelSize: CGSize

    private var trimmedActionLabel: String? {
        guard let raw = state.agentActionLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Companion mini BrandMark + adaptive Liquid Glass action pill offset down-right from arrow tip
            companionBadge
                .padding(.leading, tipOffset.x + 17)
                .padding(.top, tipOffset.y + 17)

            // Angled luminous macOS-native glass pointer arrow with exact (0, 0) hotspot at tipOffset
            pointerArrow
                .padding(.leading, tipOffset.x)
                .padding(.top, tipOffset.y)
        }
        .frame(width: panelSize.width, height: panelSize.height, alignment: .topLeading)
        .background(Color.clear)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: trimmedActionLabel)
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
        .rotationEffect(.degrees(motion.tiltDegrees), anchor: .topLeading)
        .shadow(color: Color.black.opacity(0.26), radius: 2.5, x: 0, y: 1.5)
        .shadow(color: Color.black.opacity(0.20), radius: 7, x: 0, y: 4)
        .shadow(color: Color(red: 0.14, green: 0.68, blue: 0.98).opacity(0.28), radius: 6, x: 0, y: 1)
    }

    @ViewBuilder
    private var companionBadge: some View {
        let palette = GlassPalette(colorScheme)

        if let label = trimmedActionLabel {
            HStack(spacing: 6) {
                BrandMarkView(phase: state.phase, audioLevel: state.audioRMS, size: 20, showPhaseRing: true)

                Text(label)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 224, alignment: .leading)
            }
            .padding(.leading, 5)
            .padding(.trailing, 11)
            .padding(.vertical, 4)
            .liquidGlassPlatter(
                cornerRadius: 14,
                tint: nil,
                clearStyle: false,
                interactive: false
            )
            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
        } else {
            ZStack {
                BrandMarkView(phase: state.phase, audioLevel: state.audioRMS, size: 20, showPhaseRing: true)
            }
            .frame(width: 28, height: 28)
            .liquidGlassPlatter(
                cornerRadius: 14,
                tint: nil,
                clearStyle: false,
                interactive: false
            )
            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
        }
    }
}

// MARK: - Public AgentCursorPanelController

/// Manages the floating, click-through agent cursor overlay with 60Hz spring-damped motion.
@MainActor
public final class AgentCursorPanelController {
    private static let panelSize = CGSize(width: 340, height: 104)
    private static let tipOffset = CGPoint(x: 14, y: 14)

    // Spring-damper physics constants (critically damped glide with crisp settle)
    private static let springStiffness: CGFloat = 260.0
    private static let springDamping: CGFloat = 29.0
    private static let frameInterval: TimeInterval = 1.0 / 60.0

    private let state: AppState
    private let motion: AgentCursorMotionModel
    private let panel: NSPanel
    private var cancellables: Set<AnyCancellable> = []

    private nonisolated(unsafe) var motionTimer: Timer?
    private var isVisible: Bool = false
    private var currentTipPoint: CGPoint
    private var targetTipPoint: CGPoint
    private var velocity: CGPoint = .zero

    /// Reflects whether the floating agent cursor is currently visible (driven by `state.agentCursorVisible`).
    public var isPanelVisible: Bool { isVisible || (panel.isVisible && panel.alphaValue > 0.01) }
    internal var panelAlphaValue: CGFloat { panel.alphaValue }

    @MainActor
    public init(state: AppState) {
        self.state = state
        let motion = AgentCursorMotionModel()
        self.motion = motion

        let initialTip = cgPointToAppKit(state.agentCursorTarget)
        self.currentTipPoint = initialTip
        self.targetTipPoint = initialTip

        let initialOrigin = Self.panelOrigin(forAppKitTip: initialTip)
        let panel = AgentCursorPanel(
            contentRect: NSRect(origin: initialOrigin, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Nil appearance lets the cursor badge track macOS Light/Dark Liquid Glass natively.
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
            state: state,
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
        motionTimer?.invalidate()
    }

    @MainActor
    public func show() {
        let wasVisible = isVisible
        isVisible = true

        if !wasVisible {
            // Sync to the latest target position before revealing
            let latestTarget = cgPointToAppKit(state.agentCursorTarget)
            targetTipPoint = latestTarget
            currentTipPoint = latestTarget
            velocity = .zero
            motion.reset()
            panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
        }

        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }

        startMotionTimerIfNeeded()
    }

    @MainActor
    public func hide() {
        let wasVisible = isVisible
        isVisible = false
        stopMotionTimer()
        motion.reset()

        guard wasVisible || panel.isVisible else {
            panel.alphaValue = 0.0
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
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
                self.targetTipPoint = appKitTarget
                if !self.isVisible {
                    self.currentTipPoint = appKitTarget
                    self.velocity = .zero
                }
            }
            .store(in: &cancellables)

        state.$agentActionLabel
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                if self.isVisible {
                    self.panel.contentView?.needsLayout = true
                }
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

    // MARK: - 60Hz Spring-Damped Motion

    @MainActor
    private func startMotionTimerIfNeeded() {
        guard motionTimer == nil else { return }
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepSpringMotion()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        motionTimer = timer
    }

    @MainActor
    private func stopMotionTimer() {
        motionTimer?.invalidate()
        motionTimer = nil
    }

    @MainActor
    private func stepSpringMotion() {
        guard isVisible else {
            stopMotionTimer()
            return
        }

        let dx = targetTipPoint.x - currentTipPoint.x
        let dy = targetTipPoint.y - currentTipPoint.y
        let distance = hypot(dx, dy)
        let speed = hypot(velocity.x, velocity.y)

        if distance < 0.25 && speed < 0.5 {
            if currentTipPoint != targetTipPoint {
                currentTipPoint = targetTipPoint
                velocity = .zero
                panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
            }
            motion.reset()
            return
        }

        let dt = CGFloat(Self.frameInterval)
        let ax = Self.springStiffness * dx - Self.springDamping * velocity.x
        let ay = Self.springStiffness * dy - Self.springDamping * velocity.y

        velocity.x += ax * dt
        velocity.y += ay * dt

        currentTipPoint.x += velocity.x * dt
        currentTipPoint.y += velocity.y * dt

        // Subtle aerodynamic tilt anchored at exact (0, 0) tip hotspot during glides
        let rawTilt = Double(velocity.x) * 0.0075
        let clampedTilt = max(-7.0, min(7.0, rawTilt))
        motion.updateTilt(clampedTilt)

        panel.setFrameOrigin(Self.panelOrigin(forAppKitTip: currentTipPoint))
    }

    /// Computes AppKit bottom-left panel origin so the arrow tip at `tipOffset` from top-left
    /// lands precisely on `appKitTip`.
    private static func panelOrigin(forAppKitTip appKitTip: CGPoint) -> NSPoint {
        NSPoint(
            x: appKitTip.x - tipOffset.x,
            y: appKitTip.y - (panelSize.height - tipOffset.y)
        )
    }
}
