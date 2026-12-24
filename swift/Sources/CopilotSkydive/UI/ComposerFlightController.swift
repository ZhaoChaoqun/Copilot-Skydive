import AppKit
import Metal
import QuartzCore
import simd

/// Screen edge hosting the macOS Dock, resolved exclusively from public `NSScreen.frame` vs `visibleFrame`.
public enum DockEdge: Equatable, Sendable {
    case bottom
    case left
    case right
}

/// Direction of a `ComposerFlight` transition between the top-bar HUD anchor and the Dock.
public enum ComposerFlightDirection: Equatable, Sendable {
    case toDock
    case fromDock
}

/// Instantaneous sampled kinematics and GPU shutter parameters along a `ComposerFlightTrajectory`.
public struct ComposerFlightSample: Equatable, Sendable {
    public let progress: Double
    public let center: CGPoint
    public let velocity: CGVector
    public let scale: CGFloat
    public let blossomProgress: CGFloat
    public let opacity: Float
    public let shutterUV: SIMD2<Float>
    public let isComplete: Bool

    public init(
        progress: Double,
        center: CGPoint,
        velocity: CGVector,
        scale: CGFloat,
        blossomProgress: CGFloat,
        opacity: Float,
        shutterUV: SIMD2<Float>,
        isComplete: Bool
    ) {
        self.progress = progress
        self.center = center
        self.velocity = velocity
        self.scale = scale
        self.blossomProgress = blossomProgress
        self.opacity = opacity
        self.shutterUV = shutterUV
        self.isComplete = isComplete
    }
}

/// Pure, testable flight kinematics and public-API Dock endpoint resolver for `ComposerFlight`.
public struct ComposerFlightTrajectory: Equatable, Sendable {
    public static let defaultDuration: Double = 0.26
    public static let minReversalDuration: Double = 0.16
    public static let shutterExposureSeconds: Double = 0.011
    public static let maxShutterStreakPoints: Double = 42.0
    public static let dockEdgeInsetThreshold: CGFloat = 12.0
    public static let minDockMarginPoints: CGFloat = 28.0

    public let direction: ComposerFlightDirection
    public let dockEdge: DockEdge
    public let startCenter: CGPoint
    public let endCenter: CGPoint
    public let startVelocity: CGVector
    public let startBlossomProgress: CGFloat
    public let endBlossomProgress: CGFloat
    public let startScale: CGFloat
    public let startOpacity: Float
    public let duration: Double

    public init(
        direction: ComposerFlightDirection,
        dockEdge: DockEdge,
        startCenter: CGPoint,
        endCenter: CGPoint,
        startVelocity: CGVector = .zero,
        startBlossomProgress: CGFloat,
        endBlossomProgress: CGFloat,
        startScale: CGFloat? = nil,
        startOpacity: Float? = nil,
        duration: Double = ComposerFlightTrajectory.defaultDuration
    ) {
        self.direction = direction
        self.dockEdge = dockEdge
        self.startCenter = startCenter
        self.endCenter = endCenter
        let safeVx = startVelocity.dx.isFinite ? startVelocity.dx : 0
        let safeVy = startVelocity.dy.isFinite ? startVelocity.dy : 0
        self.startVelocity = CGVector(dx: safeVx, dy: safeVy)
        self.startBlossomProgress = min(1, max(0, startBlossomProgress))
        self.endBlossomProgress = min(1, max(0, endBlossomProgress))
        self.startScale = startScale ?? ((direction == .toDock) ? 1.0 : 0.44)
        self.startOpacity = max(0, min(1, startOpacity ?? ((direction == .toDock) ? 1.0 : 0.0)))
        self.duration = max(0.05, duration)
    }

    /// Infers which screen edge holds the Dock using ONLY public `NSScreen.frame` vs `visibleFrame`.
    /// Falls back cleanly to `.bottom` when the Dock is auto-hidden or on bottom.
    public static func resolveDockEdge(frame: CGRect, visibleFrame: CGRect) -> DockEdge {
        let bottomInset = max(0, visibleFrame.minY - frame.minY)
        let leftInset = max(0, visibleFrame.minX - frame.minX)
        let rightInset = max(0, frame.maxX - visibleFrame.maxX)

        if leftInset > dockEdgeInsetThreshold && leftInset >= bottomInset && leftInset >= rightInset {
            return .left
        }
        if rightInset > dockEdgeInsetThreshold && rightInset >= bottomInset && rightInset > leftInset {
            return .right
        }
        return .bottom
    }

    /// Resolves the AppKit-coordinate Dock target anchor for a display using only public screen rects.
    public static func resolveDockAnchor(frame: CGRect, visibleFrame: CGRect) -> CGPoint {
        let edge = resolveDockEdge(frame: frame, visibleFrame: visibleFrame)
        switch edge {
        case .bottom:
            let inset = max(0, visibleFrame.minY - frame.minY)
            return CGPoint(
                x: visibleFrame.midX,
                y: frame.minY + max(minDockMarginPoints, inset * 0.5)
            )
        case .left:
            let inset = max(0, visibleFrame.minX - frame.minX)
            return CGPoint(
                x: frame.minX + max(minDockMarginPoints, inset * 0.5),
                y: visibleFrame.midY
            )
        case .right:
            let inset = max(0, frame.maxX - visibleFrame.maxX)
            return CGPoint(
                x: frame.maxX - max(minDockMarginPoints, inset * 0.5),
                y: visibleFrame.midY
            )
        }
    }

    /// Computes transparent flight carrier canvas dimensions with generous directional motion-blur headroom
    /// so the 21-tap shutter streak and `r = 1.08` AA skirt never clip at carrier panel boundaries.
    public static func carrierSize(capsuleSize: CGSize, blossomDiameter: CGFloat) -> CGSize {
        let w = max(capsuleSize.width + 64, max(blossomDiameter + 140, 220))
        let h = max(capsuleSize.height + 140, max(blossomDiameter + 140, 220))
        return CGSize(width: ceil(w), height: ceil(h))
    }

    /// Constructs a hide (`.toDock`) or reveal (`.fromDock`) trajectory, supporting smooth mid-flight
    /// reversal from `startCenterOverride` without teleporting back to the nominal origin.
    public static func make(
        direction: ComposerFlightDirection,
        composerCenter: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        startCenterOverride: CGPoint? = nil,
        startVelocityOverride: CGVector? = nil,
        startBlossomProgress: CGFloat? = nil,
        endBlossomProgress: CGFloat? = nil,
        startScaleOverride: CGFloat? = nil,
        startOpacityOverride: Float? = nil,
        duration: Double = defaultDuration
    ) -> ComposerFlightTrajectory {
        let edge = resolveDockEdge(frame: screenFrame, visibleFrame: visibleFrame)
        let dockAnchor = resolveDockAnchor(frame: screenFrame, visibleFrame: visibleFrame)
        let nominalStart = (direction == .toDock) ? composerCenter : dockAnchor
        let targetEnd = (direction == .toDock) ? dockAnchor : composerCenter
        let actualStart = startCenterOverride ?? nominalStart

        let effectiveDuration: Double
        if let override = startCenterOverride {
            let nominalDist = hypot(targetEnd.x - nominalStart.x, targetEnd.y - nominalStart.y)
            let actualDist = hypot(targetEnd.x - override.x, targetEnd.y - override.y)
            let ratio = nominalDist > 1 ? min(1.0, max(0.35, actualDist / nominalDist)) : 1.0
            effectiveDuration = max(minReversalDuration, duration * ratio)
        } else {
            effectiveDuration = duration
        }

        // Preserve first-order velocity on mid-flight reversal, bounded gently to prevent screen overshoot.
        let boundedVelocity: CGVector
        if let v0 = startVelocityOverride {
            let chordDist = max(120.0, Double(hypot(targetEnd.x - actualStart.x, targetEnd.y - actualStart.y)))
            let maxSpeed = min(8000.0, (chordDist * 1.6) / effectiveDuration)
            let speed = hypot(Double(v0.dx), Double(v0.dy))
            if speed > maxSpeed && speed > 1e-6 {
                let s = maxSpeed / speed
                boundedVelocity = CGVector(dx: Double(v0.dx) * s, dy: Double(v0.dy) * s)
            } else {
                boundedVelocity = v0
            }
        } else {
            boundedVelocity = .zero
        }

        let resolvedStartBlossom: CGFloat
        let resolvedEndBlossom: CGFloat
        switch direction {
        case .toDock:
            resolvedStartBlossom = startBlossomProgress ?? 0.0
            resolvedEndBlossom = endBlossomProgress ?? 1.0
        case .fromDock:
            resolvedStartBlossom = startBlossomProgress ?? 1.0
            resolvedEndBlossom = endBlossomProgress ?? 0.0
        }

        return ComposerFlightTrajectory(
            direction: direction,
            dockEdge: edge,
            startCenter: actualStart,
            endCenter: targetEnd,
            startVelocity: boundedVelocity,
            startBlossomProgress: resolvedStartBlossom,
            endBlossomProgress: resolvedEndBlossom,
            startScale: startScaleOverride,
            startOpacity: startOpacityOverride,
            duration: effectiveDuration
        )
    }

    /// Evaluates smooth quintic Hermite flight position, velocity, blossom morph, opacity, and Metal UV shutter vector.
    /// Preserves exact first-order launch velocity (`P'(0) = startVelocity`) for seamless mid-air reversals
    /// while guaranteeing zero-velocity, zero-jerk arrival (`P'(1) = 0, P''(1) = 0`).
    public func sample(at elapsed: Double, carrierSize: CGSize) -> ComposerFlightSample {
        let u = min(1.0, max(0.0, elapsed / duration))
        let isComplete = elapsed >= duration

        // Quintic smootherstep + Hermite launch tangent h(u) = u * (1 - u)^3:
        // h(0) = 0, h(1) = 0, h'(0) = 1, h'(1) = 0, h''(1) = 0.
        let oneMinusU = 1.0 - u
        let s = u * u * u * (10.0 - 15.0 * u + 6.0 * u * u)
        let dsdu = 30.0 * u * u * oneMinusU * oneMinusU
        let h = u * oneMinusU * oneMinusU * oneMinusU
        let dhdu = oneMinusU * oneMinusU * (1.0 - 4.0 * u)

        let dx = Double(endCenter.x - startCenter.x)
        let dy = Double(endCenter.y - startCenter.y)
        let m0x = Double(startVelocity.dx) * duration
        let m0y = Double(startVelocity.dy) * duration

        let center = CGPoint(
            x: Double(startCenter.x) + dx * s + m0x * h,
            y: Double(startCenter.y) + dy * s + m0y * h
        )
        let invDuration = 1.0 / duration
        let velocity = CGVector(
            dx: (dx * dsdu + m0x * dhdu) * invDuration,
            dy: (dy * dsdu + m0y * dhdu) * invDuration
        )

        let blossomProgress: CGFloat
        let scale: CGFloat
        let opacity: Float
        switch direction {
        case .toDock:
            let morphT = Self.smoothstep(edge0: 0.0, edge1: 0.38, x: u)
            blossomProgress = startBlossomProgress + (endBlossomProgress - startBlossomProgress) * CGFloat(morphT)
            scale = startScale + (0.44 - startScale) * CGFloat(s)
            let fadeOut = Self.smoothstep(edge0: 0.78, edge1: 1.0, x: u)
            opacity = startOpacity * Float(1.0 - fadeOut)
        case .fromDock:
            let morphT = Self.smoothstep(edge0: 0.62, edge1: 1.0, x: u)
            blossomProgress = startBlossomProgress + (endBlossomProgress - startBlossomProgress) * CGFloat(morphT)
            // Subtle clean arrival pulse that settles to exact 1.0 at landing.
            let pulseWindow = Self.smoothstep(edge0: 0.70, edge1: 1.0, x: u)
            let arrivalPulse = 0.035 * sin(.pi * pulseWindow)
            scale = startScale + (1.0 - startScale) * CGFloat(s) + CGFloat(arrivalPulse)
            let fadeIn = Self.smoothstep(edge0: 0.0, edge1: 0.22, x: u)
            opacity = startOpacity + (1.0 - startOpacity) * Float(fadeIn)
        }

        // Convert AppKit velocity (+y up) to Metal UV shutter half-span (+v down), clamped safely inside headroom.
        let safeW = max(1.0, Double(carrierSize.width))
        let safeH = max(1.0, Double(carrierSize.height))
        var streakX = Double(velocity.dx) * (0.5 * Self.shutterExposureSeconds)
        var streakY = Double(velocity.dy) * (0.5 * Self.shutterExposureSeconds)
        let maxStreak = min(Self.maxShutterStreakPoints, min(safeW, safeH) * 0.22)
        let streakLen = hypot(streakX, streakY)
        if streakLen > maxStreak && streakLen > 1e-6 {
            let clampScale = maxStreak / streakLen
            streakX *= clampScale
            streakY *= clampScale
        }
        let shutterUV: SIMD2<Float>
        if streakLen < 1e-4 || isComplete {
            shutterUV = .zero
        } else {
            shutterUV = SIMD2<Float>(Float(streakX / safeW), Float(-streakY / safeH))
        }

        return ComposerFlightSample(
            progress: u,
            center: center,
            velocity: velocity,
            scale: scale,
            blossomProgress: min(1, max(0, blossomProgress)),
            opacity: max(0, min(1, opacity)),
            shutterUV: shutterUV,
            isComplete: isComplete
        )
    }

    private static func smoothstep(edge0: Double, edge1: Double, x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - edge0) / max(1e-9, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }
}

// MARK: - Non-Input Transparent Flight Carrier Panel

/// Permanently click-through, non-activating floating panel hosting the Metal flight carrier surface.
private final class FlightCarrierPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FlightDisplayLinkProxy: NSObject {
    weak var owner: ComposerFlightController?
    init(owner: ComposerFlightController) { self.owner = owner }
    @objc func tick(_ sender: CADisplayLink) { owner?.handleDisplayLinkTick(sender) }
}

/// Lightweight Metal-backed NSView rendering a single flying Blossom frame through `dockShutter`.
@MainActor
private final class FlightMetalCanvasView: NSView {
    private let renderer: BlossomMetalRenderer?
    private(set) var drawnFrameCount: UInt64 = 0

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        renderer = MTLCreateSystemDefaultDevice().flatMap { try? BlossomMetalRenderer(device: $0) }
        super.init(frame: frameRect)
        if let renderer {
            let metal = CAMetalLayer()
            metal.device = renderer.queue.device
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.isOpaque = false
            layer = metal
        } else {
            layer = CAShapeLayer()
        }
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func draw(
        state: BlossomSurfaceState,
        acoustics: BlossomAcousticEngine,
        shutterUV: SIMD2<Float>,
        opacity: Float
    ) {
        guard let window, !bounds.isEmpty else { return }
        layer?.contentsScale = window.backingScaleFactor
        guard let renderer, let metal = layer as? CAMetalLayer else {
            drawFallback(state: state, opacity: opacity)
            return
        }
        let pixels = convertToBacking(bounds).size
        if pixels.width < 1 || pixels.height < 1 { return }
        if metal.drawableSize != pixels {
            metal.drawableSize = pixels
        }
        guard let drawable = metal.nextDrawable(),
              let buffer = renderer.queue.makeCommandBuffer()
        else { return }
        renderer.encodeWithShutter(
            into: buffer,
            texture: drawable.texture,
            size: bounds.size,
            state: state,
            acoustics: acoustics,
            press: 0,
            mood: BlossomMoodWeights(state: state),
            shutter: shutterUV,
            opacity: opacity
        )
        buffer.present(drawable)
        buffer.commit()
        drawnFrameCount &+= 1
    }

    func releaseOffscreenResources() {
        renderer?.releaseOffscreenResources()
    }

    private func drawFallback(state: BlossomSurfaceState, opacity: Float) {
        guard let shape = layer as? CAShapeLayer else { return }
        let contour = BlossomContour(state: state)
        let scale = contour.fitScale(in: bounds.size)
        let points = contour.outline().map {
            CGPoint(x: bounds.midX + CGFloat($0.x) * scale, y: bounds.midY + CGFloat($0.y) * scale)
        }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.path = path
        shape.opacity = opacity
        shape.fillColor = NSColor.systemCyan.withAlphaComponent(0.75).cgColor
        shape.strokeColor = NSColor.white.withAlphaComponent(0.7).cgColor
        CATransaction.commit()
    }
}

// MARK: - ComposerFlightController

/// Drives Top-Bar <-> Dock hide/reveal flights on a lightweight click-through transparent carrier
/// with live 21-tap directional GPU motion blur (`dockShutter`) and strictly 0 FPS idle teardown.
@MainActor
public final class ComposerFlightController {
    private struct ActiveFlight {
        let generation: UInt64
        let trajectory: ComposerFlightTrajectory
        let baseState: BlossomSurfaceState
        let carrierSize: CGSize
        let startedAt: CFTimeInterval
        var currentSample: ComposerFlightSample
        let onComplete: (() -> Void)?
    }

    private let panel: FlightCarrierPanel
    private let canvasView: FlightMetalCanvasView
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: FlightDisplayLinkProxy?
    private var safetyTimeoutTask: Task<Void, Never>?
    private var activeFlight: ActiveFlight?
    private var acoustics = BlossomAcousticEngine()
    private(set) public var flightGeneration: UInt64 = 0

    internal var safetyTimeoutMarginSeconds: Double = 0.15
    internal var flightDurationOverrideForTesting: Double? = nil
    internal var disableDisplayLinkForTesting: Bool = false
    internal var flightCarrierPanelForTesting: NSPanel { panel }
    internal var isDisplayLinkPausedForTesting: Bool { displayLink?.isPaused ?? true }
    internal var drawnFrameCountForTesting: UInt64 { canvasView.drawnFrameCount }
    private(set) internal var displayLinkCreationCountForTesting: UInt64 = 0
    public var isFlying: Bool { activeFlight != nil }
    public var activeDirection: ComposerFlightDirection? { activeFlight?.trajectory.direction }
    public var activeFlightCenter: CGPoint? { activeFlight?.currentSample.center }
    public var activeFlightVelocity: CGVector? { activeFlight?.currentSample.velocity }

    public init() {
        let initialSize = CGSize(width: 220, height: 220)
        let carrier = FlightCarrierPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        carrier.appearance = nil
        carrier.isOpaque = false
        carrier.backgroundColor = .clear
        carrier.hasShadow = false
        carrier.level = resolveOverlayWindowLevel(.statusBar)
        carrier.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        carrier.ignoresMouseEvents = true
        carrier.acceptsMouseMovedEvents = false
        carrier.isMovableByWindowBackground = false
        carrier.hidesOnDeactivate = false
        carrier.isReleasedWhenClosed = false
        carrier.animationBehavior = .none
        applyOverlaySharingType(to: carrier)

        let canvas = FlightMetalCanvasView(frame: NSRect(origin: .zero, size: initialSize))
        canvas.autoresizingMask = [.width, .height]
        carrier.contentView = canvas

        self.panel = carrier
        self.canvasView = canvas
    }

    deinit {
        safetyTimeoutTask?.cancel()
        displayLink?.invalidate()
        let panelRef = panel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                panelRef.orderOut(nil)
            }
        }
    }

    /// Launches a `.toDock` flight from the Composer's visible center down to the active screen's Dock.
    /// Under `reduceMotion == true`, skips flight immediately and invokes `onComplete` with 0 FPS overhead.
    public func flyToDock(
        from composerCenter: CGPoint,
        screen: NSScreen?,
        surfaceState: BlossomSurfaceState,
        reduceMotion: Bool,
        onComplete: (() -> Void)? = nil
    ) {
        if reduceMotion {
            cancel()
            onComplete?()
            return
        }
        startFlight(
            direction: .toDock,
            composerCenter: composerCenter,
            screen: screen,
            surfaceState: surfaceState,
            onComplete: onComplete
        )
    }

    /// Launches a `.fromDock` reveal flight from the active screen's Dock back to `composerCenter`.
    /// Under `reduceMotion == true`, skips flight immediately and invokes `onArrival` synchronously.
    public func flyFromDock(
        to composerCenter: CGPoint,
        screen: NSScreen?,
        surfaceState: BlossomSurfaceState,
        reduceMotion: Bool,
        onArrival: @escaping () -> Void
    ) {
        if reduceMotion {
            cancel()
            onArrival()
            return
        }
        startFlight(
            direction: .fromDock,
            composerCenter: composerCenter,
            screen: screen,
            surfaceState: surfaceState,
            onComplete: onArrival
        )
    }

    /// Cancels any active flight immediately, hiding the carrier panel and pausing DisplayLink to 0 FPS.
    public func cancel() {
        flightGeneration &+= 1
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        activeFlight = nil
        teardownCarrier()
    }

    /// Deterministic test hook advancing the active flight directly to `elapsed` seconds.
    @discardableResult
    internal func stepFlightForTesting(elapsed: Double) -> ComposerFlightSample? {
        guard let flight = activeFlight else { return nil }
        return advanceFlight(flight, elapsed: elapsed)
    }

    // MARK: - Flight Execution

    private func startFlight(
        direction: ComposerFlightDirection,
        composerCenter: CGPoint,
        screen: NSScreen?,
        surfaceState: BlossomSurfaceState,
        onComplete: (() -> Void)?
    ) {
        let targetScreen = screen ?? ActiveDisplayResolver.currentActiveScreen()
        let screenFrame = targetScreen?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 70, width: 1512, height: 874)

        // Seamless mid-flight reversal: preserve live position, first-order velocity, scale, and opacity.
        let liveSample = activeFlight?.currentSample

        flightGeneration &+= 1
        let generation = flightGeneration

        let trajectory = ComposerFlightTrajectory.make(
            direction: direction,
            composerCenter: composerCenter,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            startCenterOverride: liveSample?.center,
            startVelocityOverride: liveSample?.velocity,
            startBlossomProgress: liveSample?.blossomProgress ?? ((direction == .toDock) ? surfaceState.blossomProgress : 1.0),
            endBlossomProgress: (direction == .toDock) ? 1.0 : surfaceState.blossomProgress,
            startScaleOverride: liveSample?.scale,
            startOpacityOverride: liveSample?.opacity,
            duration: flightDurationOverrideForTesting ?? ComposerFlightTrajectory.defaultDuration
        )

        let carrierSize = ComposerFlightTrajectory.carrierSize(
            capsuleSize: surfaceState.capsuleSize,
            blossomDiameter: surfaceState.blossomDiameter
        )

        var sanitizedState = surfaceState
        sanitizedState.isDormant = false
        sanitizedState.reduceMotion = false
        sanitizedState.flex = .zero

        let initialSample = trajectory.sample(at: 0, carrierSize: carrierSize)
        let flight = ActiveFlight(
            generation: generation,
            trajectory: trajectory,
            baseState: sanitizedState,
            carrierSize: carrierSize,
            startedAt: CACurrentMediaTime(),
            currentSample: initialSample,
            onComplete: onComplete
        )
        activeFlight = flight

        // Position & order carrier on the destination display BEFORE reading backingScaleFactor,
        // rendering the first frame, and creating a fresh screen-bound CADisplayLink.
        positionCarrier(center: initialSample.center, size: carrierSize)
        applyOverlaySharingType(to: panel)
        orderOverlayPanelFront(panel)
        renderSample(initialSample, for: flight)
        startDisplayLink()
        scheduleSafetyTimeout(for: flight)
    }

    fileprivate func handleDisplayLinkTick(_ sender: CADisplayLink) {
        guard let flight = activeFlight else {
            teardownCarrier()
            return
        }
        let elapsed = max(0, CACurrentMediaTime() - flight.startedAt)
        _ = advanceFlight(flight, elapsed: elapsed)
    }

    @discardableResult
    private func advanceFlight(_ flight: ActiveFlight, elapsed: Double) -> ComposerFlightSample {
        guard activeFlight?.generation == flight.generation else {
            return flight.currentSample
        }
        let sample = flight.trajectory.sample(at: elapsed, carrierSize: flight.carrierSize)
        var updated = flight
        updated.currentSample = sample
        activeFlight = updated

        if sample.isComplete {
            completeActiveFlight(updated)
            return sample
        }

        positionCarrier(center: sample.center, size: flight.carrierSize)
        renderSample(sample, for: updated)
        return sample
    }

    private func completeActiveFlight(_ flight: ActiveFlight) {
        guard activeFlight?.generation == flight.generation else { return }
        let completion = flight.onComplete
        let completedGeneration = flight.generation
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        activeFlight = nil
        teardownCarrier()
        if flightGeneration == completedGeneration {
            completion?()
        }
    }

    private func scheduleSafetyTimeout(for flight: ActiveFlight) {
        safetyTimeoutTask?.cancel()
        let timeoutSeconds = max(0.01, flight.trajectory.duration + safetyTimeoutMarginSeconds)
        let timeoutNs = UInt64(timeoutSeconds * 1_000_000_000)
        let generation = flight.generation
        safetyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard let self, !Task.isCancelled else { return }
            guard let current = self.activeFlight, current.generation == generation else { return }
            self.completeActiveFlight(current)
        }
    }

    private func positionCarrier(center: CGPoint, size: CGSize) {
        let frame = NSRect(
            x: round(center.x - size.width * 0.5),
            y: round(center.y - size.height * 0.5),
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: false)
        if canvasView.frame.size != size {
            canvasView.frame = NSRect(origin: .zero, size: size)
        }
    }

    private func renderSample(_ sample: ComposerFlightSample, for flight: ActiveFlight) {
        var frameState = flight.baseState
        frameState.blossomProgress = sample.blossomProgress
        frameState.capsuleSize = CGSize(
            width: max(8, flight.baseState.capsuleSize.width * sample.scale),
            height: max(8, flight.baseState.capsuleSize.height * sample.scale)
        )
        frameState.blossomDiameter = max(8, flight.baseState.blossomDiameter * sample.scale)
        canvasView.draw(
            state: frameState,
            acoustics: acoustics,
            shutterUV: sample.shutterUV,
            opacity: sample.opacity
        )
    }

    private func startDisplayLink() {
        // Always invalidate any prior DisplayLink before creating a fresh screen-bound clock
        // so cross-display mid-flight reversals pick up the destination display's VSync rate.
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil

        guard !disableDisplayLinkForTesting else { return }
        let proxy = FlightDisplayLinkProxy(owner: self)
        let link = canvasView.displayLink(
            target: proxy,
            selector: #selector(FlightDisplayLinkProxy.tick(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLinkProxy = proxy
        displayLink = link
        displayLinkCreationCountForTesting &+= 1
        link.isPaused = false
    }

    private func teardownCarrier() {
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        panel.orderOut(nil)
        canvasView.releaseOffscreenResources()
    }
}
