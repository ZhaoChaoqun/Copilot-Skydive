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

// MARK: - Custom Luminous macOS-Inspired Pointer Arrow Shape

private struct AgentPointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        // Tip vertex sits precisely at (0, 0) so hotspot math is subpixel-exact.
        path.move(to: CGPoint(x: 0.0, y: 0.0))
        path.addLine(to: CGPoint(x: w * 0.07, y: h * 0.85))
        path.addLine(to: CGPoint(x: w * 0.34, y: h * 0.64))
        path.addLine(to: CGPoint(x: w * 0.54, y: h * 0.96))
        path.addLine(to: CGPoint(x: w * 0.72, y: h * 0.87))
        path.addLine(to: CGPoint(x: w * 0.52, y: h * 0.55))
        path.addLine(to: CGPoint(x: w * 0.93, y: h * 0.49))
        path.closeSubpath()
        return path
    }
}

// MARK: - SwiftUI Cursor Overlay View

private struct AgentCursorContentView: View {
    @ObservedObject var state: AppState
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
            // Companion mini LiquidOrb + Liquid Glass action pill offset down-right from arrow tip
            companionBadge
                .padding(.leading, tipOffset.x + 16)
                .padding(.top, tipOffset.y + 16)

            // Angled luminous agent pointer arrow with exact hotspot at tipOffset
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
            colors: [
                Color(red: 0.11, green: 0.13, blue: 0.38),
                Color(red: 0.13, green: 0.32, blue: 0.72),
                Color(red: 0.12, green: 0.78, blue: 0.95)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        return ZStack {
            AgentPointerArrowShape()
                .fill(arrowGradient)
                .overlay(
                    AgentPointerArrowShape()
                        .stroke(
                            Color.white.opacity(0.96),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                        )
                )
        }
        .frame(width: 20, height: 24)
        .shadow(color: Color(red: 0.14, green: 0.76, blue: 0.96).opacity(0.42), radius: 5, x: 0, y: 1)
        .shadow(color: Color.black.opacity(0.45), radius: 4, x: 0, y: 2)
    }

    @ViewBuilder
    private var companionBadge: some View {
        let pillTint = NSColor(calibratedRed: 0.08, green: 0.13, blue: 0.27, alpha: 0.42)

        if let label = trimmedActionLabel {
            HStack(spacing: 6) {
                LiquidOrbView(phase: state.phase, audioLevel: state.audioRMS, size: 18)
                    .frame(width: 18, height: 18)

                Text(label)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 224, alignment: .leading)
            }
            .padding(.leading, 5)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .liquidGlassPlatter(
                cornerRadius: 13,
                tint: pillTint,
                clearStyle: false,
                interactive: false
            )
            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
        } else {
            ZStack {
                LiquidOrbView(phase: state.phase, audioLevel: state.audioRMS, size: 18)
                    .frame(width: 18, height: 18)
            }
            .frame(width: 24, height: 24)
            .liquidGlassPlatter(
                cornerRadius: 12,
                tint: pillTint,
                clearStyle: false,
                interactive: false
            )
            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
        }
    }
}

// MARK: - Public AgentCursorPanelController

/// Manages the floating, click-through agent cursor overlay with 60Hz spring-damped motion.
public final class AgentCursorPanelController {
    private static let panelSize = CGSize(width: 340, height: 104)
    private static let tipOffset = CGPoint(x: 14, y: 14)

    // Spring-damper physics constants (critically damped glide with crisp settle)
    private static let springStiffness: CGFloat = 260.0
    private static let springDamping: CGFloat = 29.0
    private static let frameInterval: TimeInterval = 1.0 / 60.0

    private let state: AppState
    private let panel: NSPanel
    private var cancellables: Set<AnyCancellable> = []

    private var motionTimer: Timer?
    private var isVisible: Bool = false
    private var currentTipPoint: CGPoint
    private var targetTipPoint: CGPoint
    private var velocity: CGPoint = .zero

    @MainActor
    public init(state: AppState) {
        self.state = state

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
        panel.appearance = NSAppearance(named: .darkAqua)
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
            return
        }

        let dt = CGFloat(Self.frameInterval)
        let ax = Self.springStiffness * dx - Self.springDamping * velocity.x
        let ay = Self.springStiffness * dy - Self.springDamping * velocity.y

        velocity.x += ax * dt
        velocity.y += ay * dt

        currentTipPoint.x += velocity.x * dt
        currentTipPoint.y += velocity.y * dt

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
