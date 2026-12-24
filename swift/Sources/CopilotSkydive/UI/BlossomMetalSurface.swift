import AppKit
import Metal
import QuartzCore
import SwiftUI
import simd

/// Interactive elastic glass shoulder pull state in normalized surface coordinates (`[-1, 1]`).
public struct BlossomFlexState: Equatable, Sendable {
    public static let zero = BlossomFlexState()

    /// Grab / pull anchor in normalized surface coordinates (`+x` right, `+y` up).
    public var pullPoint: SIMD2<Double>
    /// Normalized elastic shoulder pull vector (`+x` right, `+y` up), each component clamped to `[-1, 1]`.
    public var pullDisplacement: SIMD2<Double>

    public init(
        pullPoint: SIMD2<Double> = .zero,
        pullDisplacement: SIMD2<Double> = .zero
    ) {
        self.pullPoint = Self.clampedUnitBox(pullPoint)
        self.pullDisplacement = Self.clampedUnitBox(pullDisplacement)
    }

    public var isZero: Bool {
        pullDisplacement.x == 0 && pullDisplacement.y == 0
    }

    public var magnitude: Double {
        simd_length(pullDisplacement)
    }

    private static func clampedUnitBox(_ v: SIMD2<Double>) -> SIMD2<Double> {
        guard v.x.isFinite, v.y.isFinite else { return .zero }
        return SIMD2(min(1, max(-1, v.x)), min(1, max(-1, v.y)))
    }
}

/// Frame-rate-independent analytic spring for elastic glass shoulder stretch and underdamped recoil.
/// Tracks active drags briskly, holds the release shoulder anchor during elastic recoil (`PillBounce`),
/// and snaps cleanly to `.zero` at rest so the DisplayLink returns strictly to 0 FPS.
public struct BlossomFlexSpring: Equatable, Sendable {
    private static let activeTrackingDecay = 28.0
    private static let releaseRecoilDecay = 19.0
    private static let releaseRecoilFrequency = 26.0
    private static let positionSnapEpsilon = 0.0005
    private static let velocitySnapEpsilon = 0.01

    public private(set) var pullPoint: SIMD2<Double>
    public private(set) var displacement: SIMD2<Double>
    public private(set) var velocity: SIMD2<Double>

    public init(state: BlossomFlexState = .zero) {
        self.pullPoint = state.isZero ? .zero : state.pullPoint
        self.displacement = state.pullDisplacement
        self.velocity = .zero
    }

    public var state: BlossomFlexState {
        BlossomFlexState(pullPoint: pullPoint, pullDisplacement: displacement)
    }

    public var isAtRest: Bool {
        displacement == .zero && velocity == .zero
    }

    public func isActive(targeting target: BlossomFlexState) -> Bool {
        if displacement != target.pullDisplacement || velocity != .zero {
            return true
        }
        return !target.isZero && pullPoint != target.pullPoint
    }

    public mutating func reset() {
        pullPoint = .zero
        displacement = .zero
        velocity = .zero
    }

    public mutating func applyImpulse(_ velocityDelta: SIMD2<Double>, at anchor: SIMD2<Double>) {
        guard velocityDelta.x.isFinite, velocityDelta.y.isFinite else { return }
        let clampedAnchor = BlossomFlexState(pullPoint: anchor, pullDisplacement: .zero).pullPoint
        pullPoint = clampedAnchor
        velocity += SIMD2(
            min(8.0, max(-8.0, velocityDelta.x)),
            min(8.0, max(-8.0, velocityDelta.y))
        )
    }

    public mutating func advance(to target: BlossomFlexState, dt: Double) {
        guard dt.isFinite, dt > 0 else { return }

        if target.isZero {
            // Elastic release recoil: keep the release shoulder anchor while displacement bounces back.
            Self.stepAxis(
                value: &displacement.x, velocity: &velocity.x, target: 0, dt: dt,
                decay: Self.releaseRecoilDecay, frequency: Self.releaseRecoilFrequency
            )
            Self.stepAxis(
                value: &displacement.y, velocity: &velocity.y, target: 0, dt: dt,
                decay: Self.releaseRecoilDecay, frequency: Self.releaseRecoilFrequency
            )
            if simd_length(displacement) < Self.positionSnapEpsilon
                && simd_length(velocity) < Self.velocitySnapEpsilon
            {
                reset()
            }
        } else {
            // Active pull: track pointer velocity with crisp critically-damped response.
            let anchorAlpha = -expm1(-dt * Self.activeTrackingDecay)
            pullPoint += (target.pullPoint - pullPoint) * anchorAlpha
            if simd_distance(pullPoint, target.pullPoint) < Self.positionSnapEpsilon {
                pullPoint = target.pullPoint
            }
            Self.stepAxis(
                value: &displacement.x, velocity: &velocity.x, target: target.pullDisplacement.x, dt: dt,
                decay: Self.activeTrackingDecay, frequency: 0
            )
            Self.stepAxis(
                value: &displacement.y, velocity: &velocity.y, target: target.pullDisplacement.y, dt: dt,
                decay: Self.activeTrackingDecay, frequency: 0
            )
            if simd_distance(displacement, target.pullDisplacement) < Self.positionSnapEpsilon
                && simd_length(velocity) < Self.velocitySnapEpsilon
            {
                displacement = target.pullDisplacement
                velocity = .zero
            }
        }
    }

    private static func stepAxis(
        value: inout Double, velocity: inout Double, target: Double,
        dt: Double, decay: Double, frequency: Double
    ) {
        let offset = value - target
        let c = cos(frequency * dt)
        let s = frequency == 0 ? dt : sin(frequency * dt) / frequency
        let fade = exp(-decay * dt)
        value = target + fade * (offset * c + (velocity + decay * offset) * s)
        velocity = fade * (velocity * c - (decay * velocity + (decay * decay + frequency * frequency) * offset) * s)
    }
}

/// Sizes are in points. The surface is centered in the proposed view bounds.
public struct BlossomSurfaceState: Equatable, Sendable {
    public var blossomProgress: CGFloat
    public var capsuleSize: CGSize
    public var blossomDiameter: CGFloat
    public var voiceLevel: Float
    public var isVoiceActive: Bool
    public var isWorking: Bool
    public var isMuted: Bool
    public var isHovering: Bool
    public var isPressed: Bool
    public var isDormant: Bool
    public var reduceMotion: Bool
    public var isDarkAppearance: Bool
    public var flex: BlossomFlexState

    public init(
        blossomProgress: CGFloat = 0, capsuleSize: CGSize = CGSize(width: 280, height: 48),
        blossomDiameter: CGFloat = 64, voiceLevel: Float = 0, isVoiceActive: Bool = false,
        isWorking: Bool = false, isMuted: Bool = false, isHovering: Bool = false,
        isPressed: Bool = false, isDormant: Bool = false, reduceMotion: Bool = false,
        isDarkAppearance: Bool = false, flex: BlossomFlexState = .zero
    ) {
        self.blossomProgress = blossomProgress
        self.capsuleSize = capsuleSize
        self.blossomDiameter = blossomDiameter
        self.voiceLevel = voiceLevel
        self.isVoiceActive = isVoiceActive
        self.isWorking = isWorking
        self.isMuted = isMuted
        self.isHovering = isHovering
        self.isPressed = isPressed
        self.isDormant = isDormant
        self.reduceMotion = reduceMotion
        self.isDarkAppearance = isDarkAppearance
        self.flex = reduceMotion ? .zero : flex
    }

    fileprivate var targetEnergy: Double {
        BlossomAcousticEngine.targetLevel(
            voiceLevel: voiceLevel, isVoiceActive: isVoiceActive, isWorking: isWorking,
            isMuted: isMuted, isDormant: isDormant
        )
    }
}

// MARK: - Medial spine and polar mesh

struct BlossomContour: Equatable {
    static let segments = 240
    static let cleftDepth = 0.16
    let radius: Double
    let spine: Double
    let bloom: Double
    let vertical: Bool
    let flex: BlossomFlexState

    init(state: BlossomSurfaceState) {
        let p = min(1, max(0, Double(state.blossomProgress)))
        let t = p * p * (3 - 2 * p)
        let w = max(1, Double(state.capsuleSize.width))
        let h = max(1, Double(state.capsuleSize.height))
        vertical = h > w
        radius = 0.5 * (min(w, h) * (1 - t) + max(1, Double(state.blossomDiameter)) * t)
        spine = 0.5 * abs(w - h) * (1 - t)
        // Limit the indentation on a long straight rail to a fraction of its height.
        bloom = t * radius / (radius + spine)
        flex = state.reduceMotion ? .zero : state.flex
    }

    var nominalHalfExtents: SIMD2<Double> {
        SIMD2(vertical ? radius : radius + spine, vertical ? radius + spine : radius)
    }

    /// Uniform arclength on the underlying stadium, modulated by the 6-petal rosette
    /// and an optional C-infinity localized elastic glass shoulder stretch.
    func point(at angle: Double) -> SIMD2<Double> {
        let turn = angle * (2 / .pi) - (vertical ? 1 : 0)
        let q = turn - 4 * floor(turn / 4)
        let f = 1 - abs(1 - q.truncatingRemainder(dividingBy: 2))
        let arc = radius * .pi / 2
        let s = f * (arc + spine)
        let a = min(s, arc) / radius
        let x = (spine - max(0, s - arc) + radius * cos(a)) * (q > 1 && q < 3 ? -1 : 1)
        let y = radius * sin(a) * (q > 2 ? -1 : 1)
        let stadium = vertical ? SIMD2(-y, x) : SIMD2(x, y)

        // Pixel-calibrated 6-petal rosette (~0.84 valley/crown ratio), with one petal pointing up.
        // Positive radial scaling preserves the stadium's strict angular order.
        let valley = 0.5 + 0.5 * cos(6 * angle)
        let base = stadium * (1 - Self.cleftDepth * bloom * valley * (0.46 + 0.54 * valley))

        return Self.applyShoulderFlex(
            to: base,
            nominalHalfExtents: nominalHalfExtents,
            radius: radius,
            fallbackUnitDirection: SIMD2(cos(angle), sin(angle)),
            flex: flex
        )
    }

    /// Pure localized elastic glass shoulder deformation shared by both the Metal polar mesh
    /// and the SwiftUI capsule glass backdrop shape (single geometric source of truth).
    static func applyShoulderFlex(
        to base: SIMD2<Double>,
        nominalHalfExtents nominal: SIMD2<Double>,
        radius: Double,
        fallbackUnitDirection: SIMD2<Double> = SIMD2(1, 0),
        flex: BlossomFlexState
    ) -> SIMD2<Double> {
        guard !flex.isZero else { return base }

        let rawDisp = flex.pullDisplacement
        let rawLen = simd_length(rawDisp)
        guard rawLen > 1e-6 else { return base }
        let mag = min(1.0, rawLen)
        let dHat = rawDisp / rawLen

        // Normalized surface coordinates in [-1, 1]^2 for smooth localized shoulder weighting.
        let u = SIMD2(base.x / max(nominal.x, 1e-6), base.y / max(nominal.y, 1e-6))
        let uLen = simd_length(u)
        let uHat = uLen > 1e-6 ? u / uLen : fallbackUnitDirection
        let dirAlign = max(-1.0, min(1.0, simd_dot(uHat, dHat)))

        // Smooth C-infinity directional activation and Gaussian shoulder locality.
        let smoothFront = pow(0.5 + 0.5 * dirAlign, 1.8)
        let smoothBack = pow(0.5 - 0.5 * dirAlign, 1.8)
        let anchorFocus: Double
        if simd_length_squared(flex.pullPoint) > 1e-8 {
            let distSq = simd_length_squared(u - flex.pullPoint)
            anchorFocus = 0.35 + 0.65 * exp(-0.95 * distSq)
        } else {
            anchorFocus = 0.80
        }

        // Positive radial stretch on pulled shoulder + soft opposite-side volume conservation.
        let radialScale = 1.0 + mag * (0.14 * smoothFront * anchorFocus - 0.05 * smoothBack * (0.6 + 0.4 * anchorFocus))
        // Bounded directional shoulder lean scaled to `radius` so star-shaped winding (`det > 0`)
        // is strictly preserved across all aspect ratios, morph stages, and extreme (±1, ±1) pulls.
        let bendOffset = dHat * (mag * radius * 0.16 * smoothFront * anchorFocus)
        return base * radialScale + bendOffset
    }

    /// Generates `segments` counterclockwise perimeter points (origin at center, `+y` up) for a capsule
    /// or multi-line rounded-rectangle shell deformed by `applyShoulderFlex`.
    static func flexedRoundedRectPoints(
        size: CGSize,
        cornerRadius: CGFloat,
        flex: BlossomFlexState,
        segments: Int = BlossomContour.segments
    ) -> [SIMD2<Double>] {
        let halfW = max(1.0, Double(size.width) * 0.5)
        let halfH = max(1.0, Double(size.height) * 0.5)
        let r = min(max(1.0, Double(cornerRadius)), min(halfW, halfH))
        let hx = max(0.0, halfW - r)
        let hy = max(0.0, halfH - r)
        let arc = r * .pi * 0.5
        let quarter = max(1e-6, hy + arc + hx)
        let nominal = SIMD2(halfW, halfH)
        let n = max(16, segments)

        return (0..<n).map { idx in
            let turn = 4.0 * Double(idx) / Double(n)
            let q = turn - 4.0 * floor(turn / 4.0)
            let f = 1.0 - abs(1.0 - q.truncatingRemainder(dividingBy: 2.0))
            let s = f * quarter
            let px: Double
            let py: Double
            if s <= hy {
                px = halfW
                py = s
            } else if s <= hy + arc {
                let a = (s - hy) / r
                px = hx + r * cos(a)
                py = hy + r * sin(a)
            } else {
                px = max(0.0, hx - (s - hy - arc))
                py = halfH
            }
            let signedX = px * ((q > 1.0 && q < 3.0) ? -1.0 : 1.0)
            let signedY = py * (q > 2.0 ? -1.0 : 1.0)
            let base = SIMD2(signedX, signedY)
            return applyShoulderFlex(
                to: base,
                nominalHalfExtents: nominal,
                radius: r,
                fallbackUnitDirection: SIMD2(cos(2.0 * .pi * Double(idx) / Double(n)),
                                             sin(2.0 * .pi * Double(idx) / Double(n))),
                flex: flex
            )
        }
    }

    /// xy: boundary, zw: tangent. 240 float4s fit in Metal's 4 KiB inline buffer.
    func outline() -> [SIMD4<Float>] {
        let n = Self.segments
        let points = (0..<n).map { SIMD2<Float>(point(at: 2 * .pi * Double($0) / Double(n))) }
        return points.indices.map { i in
            let tangent = points[(i + 1) % n] - points[(i + n - 1) % n]
            return SIMD4(points[i].x, points[i].y, tangent.x, tangent.y)
        }
    }

    /// Exact bounding half-extents guaranteed to enclose both the nominal geometry and any active
    /// elastic shoulder flex so `fitScale` keeps the outer `r = 1.08` AA skirt 100% unclipped.
    func boundingHalfExtents(for cachedOutline: [SIMD4<Float>]? = nil) -> SIMD2<Double> {
        let nominal = nominalHalfExtents
        guard !flex.isZero else { return nominal }
        let samples = cachedOutline ?? outline()
        var maxX = nominal.x
        var maxY = nominal.y
        for v in samples {
            maxX = max(maxX, Double(abs(v.x)))
            maxY = max(maxY, Double(abs(v.y)))
        }
        return SIMD2(maxX, maxY)
    }

    /// Uniform scale factor ensuring the outer `r = 1.08` AA skirt fits inside `viewport` without clipping.
    func fitScale(in viewport: CGSize) -> CGFloat {
        let extents = boundingHalfExtents()
        let halfW = CGFloat(extents.x)
        let halfH = CGFloat(extents.y)
        let skirt = CGFloat(Self.rings.last ?? 1.08)
        let sx = (0.5 * viewport.width) / max(halfW * skirt, 1)
        let sy = (0.5 * viewport.height) / max(halfH * skirt, 1)
        return min(1, max(0, min(sx, sy)))
    }

    /// One center vertex (no degenerate inner strip), then nested, homothetic
    /// rings. For adjacent rays a,b and radii 0 < u < v, both triangle areas
    /// are positive multiples of (v-u) * cross(a,b), even inside the clefts.
    static let rings: [Float] = [0.18, 0.36, 0.54, 0.69, 0.8, 0.88, 0.93, 0.965, 0.985, 1, 1.08]
    static let indices: [UInt16] = {
        var result = [UInt16]()
        let n = UInt16(segments)
        for i in 0..<n {
            var a = i + 1
            var b = (i + 1) % n + 1
            result += [0, a, b]
            for _ in rings.dropFirst() {
                result += [a, a + n, b, b, a + n, b + n]
                a += n
                b += n
            }
        }
        return result
    }()
}

// MARK: - Mood transition weights

struct BlossomMoodWeights: Equatable, Sendable {
    var listening: Double
    var working: Double
    var muted: Double

    init(state: BlossomSurfaceState) {
        let isDormantIdle = state.isDormant && !state.isVoiceActive && !state.isWorking && !state.isMuted
        let isMuted = state.isMuted || (state.isDormant && !isDormantIdle)
        muted = isMuted ? 1 : 0
        working = (!isMuted && !state.isDormant && state.isWorking) ? 1 : 0
        listening = (!isMuted && !state.isDormant && !state.isWorking && state.isVoiceActive) ? 1 : 0
    }

    mutating func advance(to target: Self, dt: Double) {
        guard dt.isFinite, dt > 0 else { return }
        // tau = 0.040s with < 0.005 snap settles crisply in ~212ms (~13 frames at 60fps).
        let decay = expm1(-dt / 0.040)
        Self.step(&listening, target.listening, decay)
        Self.step(&working, target.working, decay)
        Self.step(&muted, target.muted, decay)
    }

    func maxDelta(from target: Self) -> Double {
        max(abs(listening - target.listening), max(abs(working - target.working), abs(muted - target.muted)))
    }

    private static func step(_ value: inout Double, _ target: Double, _ decay: Double) {
        value += (value - target) * decay
        if abs(value - target) < 0.005 { value = target }
    }
}

// MARK: - Frame policy

enum BlossomFrameCadence {
    case paused, tail, active, interactive

    static func resolve(
        state: BlossomSurfaceState, acoustics: BlossomAcousticEngine = .init(),
        isMorphing: Bool = false, springActive: Bool = false, moodTransitioning: Bool = false,
        flexActive: Bool = false
    ) -> Self {
        if state.isDormant { return .paused }
        if !state.reduceMotion && (isMorphing || springActive || flexActive) { return .interactive }
        if !state.reduceMotion && moodTransitioning { return .active }
        if state.isMuted { return .paused }
        let target = state.targetEnergy
        if !state.reduceMotion && (state.isWorking || target > 0) { return .active }
        // Reduced motion needs frames only while the local light is changing.
        let difference = max(
            abs(acoustics.outerRimEnergy - target), abs(acoustics.specularEnergy - target),
            abs(acoustics.interiorSwirlEnergy - target)
        )
        if difference > 0.09 || (target > 0 && difference > 0.001) { return .active }
        return difference > 0.001 ? .tail : .paused
    }

    var range: CAFrameRateRange {
        switch self {
        case .interactive: return .init(minimum: 60, maximum: 120, preferred: 120)
        case .active: return .init(minimum: 30, maximum: 60, preferred: 60)
        case .tail: return .init(minimum: 8, maximum: 8, preferred: 8)
        case .paused: return .default
        }
    }
}

// MARK: - Renderer

/// The same draw path can target a drawable or a transparent offscreen texture.
@MainActor
final class BlossomMetalRenderer {
    private struct PipelineKey: Hashable { let registryID: UInt64; let pixelFormat: UInt }
    private static var pipelineCache: [PipelineKey: MTLRenderPipelineState] = [:]
    private static var shutterPipelineCache: [PipelineKey: MTLRenderPipelineState] = [:]

    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let shutterPipeline: MTLRenderPipelineState
    private let indices: MTLBuffer
    private var contour: BlossomContour?
    private var outline: [SIMD4<Float>] = []
    private var cachedBounds: SIMD2<Double> = .zero
    private var offscreenTexture: MTLTexture?

    static func cachedPipeline(
        for device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) throws -> MTLRenderPipelineState {
        let key = PipelineKey(registryID: device.registryID, pixelFormat: pixelFormat.rawValue)
        if let cached = pipelineCache[key] { return cached }
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "blossomVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "blossomFragment")
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let compiled = try device.makeRenderPipelineState(descriptor: descriptor)
        pipelineCache[key] = compiled
        return compiled
    }

    static func cachedShutterPipeline(
        for device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) throws -> MTLRenderPipelineState {
        let key = PipelineKey(registryID: device.registryID, pixelFormat: pixelFormat.rawValue)
        if let cached = shutterPipelineCache[key] { return cached }
        let library = try device.makeLibrary(source: shutterShaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "dockShutterVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "dockShutterFragment")
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let compiled = try device.makeRenderPipelineState(descriptor: descriptor)
        shutterPipelineCache[key] = compiled
        return compiled
    }

    init?(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        pipeline = try Self.cachedPipeline(for: device, pixelFormat: pixelFormat)
        shutterPipeline = try Self.cachedShutterPipeline(for: device, pixelFormat: pixelFormat)
        guard let queue = device.makeCommandQueue(), let indices = device.makeBuffer(
            bytes: BlossomContour.indices, length: BlossomContour.indices.count * MemoryLayout<UInt16>.stride
        ) else { return nil }
        self.queue = queue
        self.indices = indices
    }

    func releaseOffscreenResources() {
        offscreenTexture = nil
    }

    // Identical 16-byte lanes in Swift and MSL. No platform-sized scalars or bools.
    private struct Uniforms {
        var viewport: SIMD4<Float>
        var sound: SIMD4<Float>
        var style: SIMD4<Float>
        var interaction: SIMD4<Float>
        var bounds: SIMD4<Float>
    }

    private struct ShutterUniforms {
        var params: SIMD4<Float> // shutter.x, shutter.y, opacity, unused
    }

    @discardableResult
    func encode(
        into buffer: MTLCommandBuffer, texture: MTLTexture, size: CGSize,
        state: BlossomSurfaceState, acoustics: BlossomAcousticEngine, press: Double,
        mood: BlossomMoodWeights? = nil, opacity: Float = 1.0
    ) -> Bool {
        let shape = BlossomContour(state: state)
        if shape != contour {
            outline = shape.outline()
            cachedBounds = shape.boundingHalfExtents(for: outline)
            contour = shape
        }
        let resolvedMood = mood ?? BlossomMoodWeights(state: state)
        // The two oscillators share a period of 4π. Reduce in double precision
        // before uploading, so long sessions don't quantize small phase steps.
        let phase = acoustics.integratedPhase.truncatingRemainder(dividingBy: 4 * .pi)
        let clampedOpacity = max(0, min(1, opacity))
        var uniforms = Uniforms(
            viewport: .init(Float(size.width), Float(size.height), Float(shape.radius), Float(shape.spine)),
            sound: .init(Float(acoustics.outerRimEnergy), Float(acoustics.specularEnergy),
                         Float(acoustics.interiorSwirlEnergy), Float(phase)),
            style: .init(Float(resolvedMood.listening), Float(resolvedMood.working),
                         Float(resolvedMood.muted), state.isDarkAppearance ? 1 : 0),
            interaction: .init(Float(press), state.isHovering ? 1 : 0,
                               state.reduceMotion ? 1 : 0, shape.vertical ? 1 : 0),
            bounds: .init(Float(cachedBounds.x), Float(cachedBounds.y),
                          Float(shape.flex.magnitude), clampedOpacity)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setVertexBytes(outline, length: outline.count * MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setVertexBytes(BlossomContour.rings, length: BlossomContour.rings.count * MemoryLayout<Float>.stride, index: 2)
        encoder.drawIndexedPrimitives(
            type: .triangle, indexCount: BlossomContour.indices.count, indexType: .uint16,
            indexBuffer: indices, indexBufferOffset: 0
        )
        encoder.endEncoding()
        return true
    }

    /// Runs the clean-room 21-tap centered tapered directional motion blur shutter pass (`dockShutter`)
    /// from `source` into `destination`, blending 12.5% crisp center highlight (`mix(blurred, center, 0.125)`).
    func encodeShutterPass(
        into buffer: MTLCommandBuffer,
        source: MTLTexture,
        destination: MTLTexture,
        shutter: SIMD2<Float>,
        opacity: Float = 1.0
    ) {
        var uniforms = ShutterUniforms(
            params: .init(shutter.x, shutter.y, max(0, min(1, opacity)), 0)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(shutterPipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShutterUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// Renders Blossom into a reusable offscreen texture and applies the 21-tap `dockShutter` blur pass.
    /// Bypasses the offscreen pass with zero overhead whenever `shutter == (0, 0)`, preserves `opacity`
    /// even if offscreen allocation fails, and skips pass 2 if pass 1 fails to encode.
    func encodeWithShutter(
        into buffer: MTLCommandBuffer,
        texture: MTLTexture,
        size: CGSize,
        state: BlossomSurfaceState,
        acoustics: BlossomAcousticEngine,
        press: Double,
        mood: BlossomMoodWeights? = nil,
        shutter: SIMD2<Float>,
        opacity: Float = 1.0
    ) {
        let clampedOpacity = max(0, min(1, opacity))
        if simd_length_squared(shutter) < 1e-10 {
            encode(
                into: buffer, texture: texture, size: size,
                state: state, acoustics: acoustics, press: press, mood: mood,
                opacity: clampedOpacity
            )
            return
        }
        guard let scratch = reusableOffscreenTexture(matching: texture) else {
            encode(
                into: buffer, texture: texture, size: size,
                state: state, acoustics: acoustics, press: press, mood: mood,
                opacity: clampedOpacity
            )
            return
        }
        guard encode(
            into: buffer, texture: scratch, size: size,
            state: state, acoustics: acoustics, press: press, mood: mood,
            opacity: 1.0
        ) else {
            return
        }
        encodeShutterPass(
            into: buffer, source: scratch, destination: texture,
            shutter: shutter, opacity: clampedOpacity
        )
    }

    private func reusableOffscreenTexture(matching target: MTLTexture) -> MTLTexture? {
        if let existing = offscreenTexture,
           existing.width == target.width,
           existing.height == target.height,
           existing.pixelFormat == target.pixelFormat
        {
            return existing
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: target.pixelFormat,
            width: target.width,
            height: target.height,
            mipmapped: false
        )
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let created = queue.device.makeTexture(descriptor: descriptor)
        offscreenTexture = created
        return created
    }

    static let shutterShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ShutterUniforms {
        float4 params; // shutter.x, shutter.y, opacity, unused
    };

    struct ShutterOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex ShutterOut dockShutterVertex(uint id [[vertex_id]]) {
        float2 pos = float2((id == 1) ? 3.0 : -1.0, (id == 2) ? 3.0 : -1.0);
        float2 uv = float2(0.5 * pos.x + 0.5, 0.5 - 0.5 * pos.y);
        return { float4(pos, 0.0, 1.0), uv };
    }

    fragment float4 dockShutterFragment(
        ShutterOut in [[stage_in]],
        texture2d<float> source [[texture(0)]],
        constant ShutterUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(coord::normalized, address::clamp_to_zero, filter::linear);
        float4 center = source.sample(s, in.uv);
        float2 shutter = u.params.xy;
        float opacity = u.params.z;

        // Zero-cost stationary bypass: return exact center sample without extra taps.
        if (dot(shutter, shutter) < 1e-10) {
            return center * opacity;
        }

        // Clean-room 21-tap centered tapered directional motion blur along live velocity shutter vector.
        constexpr int halfTaps = 10;
        float4 accum = float4(0.0);
        float totalWeight = 0.0;
        for (int i = -halfTaps; i <= halfTaps; ++i) {
            float t = float(i) / float(halfTaps);
            float w = 0.15 + 0.85 * (0.5 + 0.5 * cos(t * 3.14159265));
            accum += source.sample(s, in.uv + shutter * t) * w;
            totalWeight += w;
        }
        float4 blurred = accum / totalWeight;
        // Blend 12.5% crisp center sample so internal crystal highlight stays luminous while streaking.
        float4 outColor = mix(blurred, center, 0.125);
        return outColor * opacity;
    }
    """

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4 viewport;      // width, height, lens radius, half spine
        float4 sound;         // rim, caustic, pigment, phase
        float4 style;         // listening, working, muted, dark
        float4 interaction;   // press, hover, reduced motion, vertical
        float4 bounds;        // maxHalfWidth, maxHalfHeight, flexMagnitude, opacity
    };

    struct Surface {
        float4 position [[position]];
        float2 point;
        float3 normal;
        float radius;
        float support;
    };

    vertex Surface blossomVertex(uint id [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                 constant float4* boundary [[buffer(1)]],
                                 constant float* rings [[buffer(2)]]) {
        constexpr uint count = \(BlossomContour.segments);
        uint i = max(1u, id) - 1u;
        float4 ray = boundary[i % count];
        float r = id == 0 ? 0.0 : rings[i / count];
        float2 p = ray.xy * r;
        // z/R = .26(1-r²) + .07 sqrt(1-r⁶). Cross the two surface
        // derivatives; the shared positive factor r cancels on the tangent.
        float x = min(r, 1.0);
        float x5 = x*x*x*x*x;
        float dz = -u.viewport.z * (.52*x + .21*x5 * rsqrt(max(.0009, 1.0 - x*x5)));
        float3 normal = normalize(cross(float3(ray.xy, dz), float3(ray.zw, 0.0)));
        // Fit the outer r=1.08 AA skirt (including elastic shoulder flex bounds) cleanly without clipping.
        float2 skirtHalf = max(u.bounds.xy * 1.08, float2(1.0));
        float fitScale = min(1.0, min((0.5 * u.viewport.x) / skirtHalf.x, (0.5 * u.viewport.y) / skirtHalf.y));
        float scale = fitScale * (1.0 - .055 * u.interaction.x * (1.0 - u.interaction.z));
        float support = dot(ray.xy, normalize(float2(ray.w, -ray.z)));
        return { float4(2.0 * p * scale / u.viewport.xy, 0.0, 1.0), p, normal, r, support };
    }

    float2 rotatePool(float2 p, float angle) {
        float c = cos(angle), s = sin(angle);
        return float2(c*p.x - s*p.y, s*p.x + c*p.y);
    }

    // A pair of bent dye fronts. The twist falls off away from each core.
    float tide(float2 p, float angle, float curl) {
        float2 v = rotatePool(p, angle + curl * exp(-1.45 * dot(p,p)));
        return v.y + .23 * sin(3.7*v.x + 1.6*v.y) + .07 * cos(5.2*v.y - 2.1*v.x);
    }

    fragment float4 blossomFragment(Surface in [[stage_in]], constant Uniforms& u [[buffer(0)]]) {
        float r = in.radius;
        float coverage = saturate(.5 + (1.0-r) / max(fwidth(r), 1e-6));
        // Convert the homothetic radius to distance along the perimeter normal.
        float band = (1.0-r) * in.support / clamp(u.viewport.z * .115, 1.6, 5.0);
        float dark = u.style.w;
        float activeSum = saturate(u.style.x) + saturate(u.style.y) + saturate(u.style.z);
        float norm = max(1.0, activeSum);
        float listen = saturate(u.style.x) / norm;
        float work = saturate(u.style.y) / norm;
        float mute = saturate(u.style.z) / norm;
        float idle = saturate(1.0 - activeSum);
        float reduced = u.interaction.z;
        float3 energy = u.sound.xyz * (1.0-mute);
        float3 moving = energy * (1.0-reduced);
        float phase = u.sound.w + .28;

        // Refract the eye ray *inside* the dome. The virtual pigment plane
        // lives in object space; the shader has no texture or backdrop inputs.
        float2 axis = mix(float2(1,0), float2(0,1), u.interaction.w);
        float2 size = u.viewport.z + axis * u.viewport.w;
        float3 crown = normalize(float3(.36 * in.point / size, 1.0));
        float3 n = normalize(mix(crown, in.normal, smoothstep(.28,.98,r)));
        float3 ray = refract(float3(0,0,-1), n, 1.0 / 1.47);
        float2 p = (in.point + .54 * u.viewport.z * ray.xy / -ray.z) / size;
        float2 dye = rotatePool(p, -.5*phase);
        float a = tide(dye - float2(.31,.14), -1.25 - .5*phase, 3.25 + .85*moving.z);
        float b = tide(p + float2(.34,.21), 1.95 + phase, -3.5 - .9*moving.z);
        float pool = smoothstep(-.46,.46, .68*a - .46*b + .37*p.y + .07);
        float silk = exp(-19.0 * powr(abs(b + .24*a), 2.0));
        float vein = exp(-120.0 * powr(abs(a - .11*b - .12), 2.0));

        // Calm translucent neutral Liquid Glass for Idle, blending smoothly into Listening / Working / Muted.
        float3 idleInk = mix(float3(.70,.75,.82), float3(.17,.20,.27), dark);
        float3 idleOpal = mix(float3(.85,.89,.95), float3(.35,.41,.51), dark);
        float3 idlePearl = mix(float3(.95,.97,1.0), float3(.56,.63,.74), dark);
        float nonMute = max(1e-4, idle + listen + work);
        float3 ink = (idleInk * idle + float3(.025,.24,.72) * listen + float3(.085,.04,.49) * work) / nonMute;
        float3 opal = (idleOpal * idle + float3(.05,.89,1.0) * listen + float3(.25,.43,1.0) * work) / nonMute;
        float3 pearl = (idlePearl * idle + float3(.49,.90,1.0) * listen + float3(.64,.34,1.0) * work) / nonMute;
        float3 pigment = mix(ink, opal, pool);
        pigment = mix(pigment, pearl, .78 * silk);
        pigment += float3(.18,.20,.28) * vein * (.82 + moving.z) * (1.0 - .45 * idle);
        float filament = b + .24*a - .15;
        pigment += float3(.08,.14,.20) * exp(-760.0 * filament*filament) * (1.0 - .5 * idle);
        pigment += (.065 + .04 * dark) * (1.0-r*r) + .105*n.y;
        pigment *= 1.0 - .26 * smoothstep(.64,1.0,r);
        pigment = mix(pigment, float3(.52,.57,.66) + (.16*pool+.07*silk-.14*r) - .12*dark, mute);

        // Four fixed softboxes in material space. Only the dye moves.
        float2 face = n.xy * rsqrt(max(1e-6, dot(n.xy,n.xy)));
        float4 lobes = saturate(float4(dot(face,float2(-.6, .8)), dot(face,float2(.8, .6)),
                                      dot(face,float2(.6,-.8)), dot(face,float2(-.8,-.6))));
        float key = dot(powr(lobes, float4(12)), float4(1,.48,.74,.36));
        float flash = dot(powr(lobes, float4(56)), float4(1,.6,.94,.5));
        float frost = 1.0 - smoothstep(.62,.98,band);
        float glint = exp(-37.0*(band-.37)*(band-.37));
        float3 silver = mix(float3(.30,.39,.58), float3(.91,.96,1.0),
                            saturate(.39 + .19*face.y + .58*key + .22*dark));
        silver += glint * (.31 + .25 * key) - .27 * smoothstep(.47,.90,band);
        silver *= .54 + .46 * smoothstep(.0,.29,band);
        // A broad overhead reflection and a narrow transmitted arc just
        // inside the cut. Both follow surface curvature, not the phase.
        float reflection = dot(n, float3(-.28,.42,.863));
        float arc = exp(-26.0*(band-1.22)*(band-1.22));
        pigment += (1.0-.7*mute) * (float3(.29,.29,.34) * powr(saturate(reflection),82.0)
                                   + float3(.13,.17,.25) * arc * (.28+key));
        float3 color = mix(pigment, silver, frost);
        color += (1.0-.7*mute) * (.18 + .32*moving.y) * flash * exp(-1.7*band*band);
        color += moving.x * float3(.10,.24,.30) * exp(-1.6*(band-1.05)*(band-1.05));
        color += (.09+.15*moving.y) * key * smoothstep(.4,.88,r) * (1.0-frost);
        // Subtle cool-cyan barge-in gleam when microphone energy rises during Working.
        float bargeIn = work * max(energy.x, energy.y);
        color += bargeIn * float3(.10,.44,.54) * (0.45 * frost + 0.55 * exp(-2.0*(band-.85)*(band-.85)));
        // Reduced Motion leaves every coordinate fixed. Voice lifts just the
        // local light and contrast; the constant-pressure cue remains visible.
        color += reduced * (.11*energy.x*frost + .10*energy.y*key*r + .09*energy.z*silk);
        color += .065*u.interaction.y - .085*u.interaction.x;
        float baseAlpha = mix(.88 + .04*dark, .96 + .025*dark, 1.0 - idle);
        float alpha = coverage * mix(baseAlpha, 1.0, frost) * saturate(u.bounds.w);
        return float4(saturate(color) * alpha, alpha);
    }
    """
}

// MARK: - Presentation clock

/// The morph follows its target without overshoot. A faster, lightly underdamped
/// spring gives press and release a little travel past rest. Both solutions are
/// closed form so a change of display cadence doesn't alter their timing.
private struct BlossomSpring {
    var value: Double
    var velocity = 0.0

    mutating func advance(to target: Double, dt: Double, decay: Double, frequency: Double = 0) {
        let offset = value - target
        let c = cos(frequency * dt)
        let s = frequency == 0 ? dt : sin(frequency * dt) / frequency
        let fade = exp(-decay * dt)
        value = target + fade * (offset * c + (velocity + decay * offset) * s)
        velocity = fade * (velocity * c - (decay * velocity + (decay * decay + frequency * frequency) * offset) * s)
        if abs(value - target) < 0.0005 && abs(velocity) < 0.01 {
            self = Self(value: target)
        }
    }
}

struct BlossomMotion {
    private(set) var target: BlossomSurfaceState
    private(set) var acoustics = BlossomAcousticEngine()
    private(set) var mood: BlossomMoodWeights
    private var morph: BlossomSpring
    private var pressure: BlossomSpring
    private(set) var flexSpring: BlossomFlexSpring
    var press: Double { pressure.value }
    var flex: BlossomFlexState { target.reduceMotion ? .zero : flexSpring.state }

    init(_ state: BlossomSurfaceState) {
        var sanitized = state
        if sanitized.reduceMotion { sanitized.flex = .zero }
        target = sanitized
        mood = BlossomMoodWeights(state: sanitized)
        morph = .init(value: sanitized.blossomProgress)
        pressure = .init(value: sanitized.isPressed ? 1 : 0)
        flexSpring = BlossomFlexSpring(state: (sanitized.reduceMotion || sanitized.isDormant) ? .zero : sanitized.flex)
    }

    var presentation: BlossomSurfaceState {
        var frame = target
        frame.blossomProgress = morph.value
        frame.flex = target.reduceMotion ? .zero : flexSpring.state
        return frame
    }

    var cadence: BlossomFrameCadence {
        BlossomFrameCadence.resolve(
            state: target, acoustics: acoustics,
            isMorphing: morph.value != target.blossomProgress || morph.velocity != 0,
            springActive: press != (target.isPressed ? 1 : 0) || pressure.velocity != 0,
            moodTransitioning: mood.maxDelta(from: BlossomMoodWeights(state: target)) > 0,
            flexActive: !target.reduceMotion && flexSpring.isActive(targeting: target.flex)
        )
    }

    mutating func setTarget(_ state: BlossomSurfaceState) {
        var sanitized = state
        if sanitized.reduceMotion { sanitized.flex = .zero }
        target = sanitized
        if sanitized.reduceMotion || sanitized.isDormant {
            morph = .init(value: sanitized.blossomProgress)
            pressure = .init(value: sanitized.isPressed ? 1 : 0)
            mood = BlossomMoodWeights(state: sanitized)
            flexSpring.reset()
        }
        if sanitized.isMuted || sanitized.isDormant { advance(by: 0) }
    }

    mutating func advance(by dt: Double) {
        morph.advance(to: target.blossomProgress, dt: dt, decay: 26)
        pressure.advance(to: target.isPressed ? 1 : 0, dt: dt, decay: 23, frequency: 27)
        mood.advance(to: BlossomMoodWeights(state: target), dt: dt)
        if target.reduceMotion || target.isDormant {
            flexSpring.reset()
        } else {
            flexSpring.advance(to: target.flex, dt: dt)
        }
        acoustics.step(
            dt: dt, voiceLevel: target.voiceLevel, isVoiceActive: target.isVoiceActive,
            isWorking: target.isWorking, isMuted: target.isMuted, isDormant: target.isDormant,
            reduceMotion: target.reduceMotion
        )
    }
}

// MARK: - SwiftUI / AppKit

/// Size the view to accommodate both endpoints. Changes to blossomProgress
/// retarget the running display-link animation, including mid-flight reversals.
public struct BlossomSurfaceView: NSViewRepresentable {
    public var state: BlossomSurfaceState

    public init(state: BlossomSurfaceState) {
        self.state = state
    }

    public func makeNSView(context: Context) -> NSView {
        BlossomHostView(state: state)
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? BlossomHostView)?.update(state)
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? BlossomHostView)?.stop()
    }
}

@MainActor
private final class BlossomDisplayLinkProxy: NSObject {
    weak var owner: BlossomHostView?
    init(owner: BlossomHostView) { self.owner = owner }
    @objc func tick(_ sender: CADisplayLink) { owner?.tick(sender) }
}

@MainActor
final class BlossomHostView: NSView {
    private static let maxElapsedStepSeconds = 0.25

    private let renderer: BlossomMetalRenderer?
    private var motion: BlossomMotion
    private var link: CADisplayLink?
    private var linkProxy: BlossomDisplayLinkProxy?
    private var lastUpdate: CFTimeInterval?
    private(set) var drawnFrameCount: UInt64 = 0

    var currentCadence: BlossomFrameCadence { motion.cadence }
    var isDisplayLinkPaused: Bool { link?.isPaused ?? true }

    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        let state = motion.target
        return NSSize(
            width: max(state.capsuleSize.width, state.blossomDiameter),
            height: max(state.capsuleSize.height, state.blossomDiameter)
        )
    }

    init(state: BlossomSurfaceState) {
        motion = BlossomMotion(state)
        renderer = MTLCreateSystemDefaultDevice().flatMap { try? BlossomMetalRenderer(device: $0) }
        super.init(frame: .zero)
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

    deinit {
        link?.invalidate()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        refresh()
    }

    override func viewDidHide() {
        super.viewDidHide()
        stop()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refresh()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
    }

    override func layout() {
        super.layout()
        refresh()
    }

    func stop() {
        link?.invalidate()
        link = nil
        linkProxy = nil
        lastUpdate = nil
    }

    func update(_ state: BlossomSurfaceState) {
        let previous = motion.target
        guard previous != state else { return }
        // Integrate the previous sample up to its change, even between frames.
        // A sample arriving during a paused interval never inherits that time.
        let now = CACurrentMediaTime()
        advance(to: now)
        motion.setTarget(state)
        if previous.capsuleSize != state.capsuleSize || previous.blossomDiameter != state.blossomDiameter {
            invalidateIntrinsicContentSize()
        }
        var visual = previous
        visual.voiceLevel = state.voiceLevel
        if visual == state && previous.targetEnergy == state.targetEnergy { return }
        refresh()
    }

    func stepForTesting(dt: Double) {
        motion.advance(by: min(max(0, dt), Self.maxElapsedStepSeconds))
        drawFrame()
        schedule(motion.cadence)
    }

    private func refresh() {
        guard let window, !isHiddenOrHasHiddenAncestor, !bounds.isEmpty else {
            stop()
            return
        }
        layer?.contentsScale = window.backingScaleFactor
        guard let metal = layer as? CAMetalLayer else {
            drawFallback()
            return
        }
        let pixels = convertToBacking(bounds).size
        if metal.drawableSize != pixels { metal.drawableSize = pixels }
        if link == nil {
            let proxy = BlossomDisplayLinkProxy(owner: self)
            let clock = displayLink(target: proxy, selector: #selector(BlossomDisplayLinkProxy.tick(_:)))
            clock.isPaused = true
            clock.add(to: .main, forMode: .common)
            linkProxy = proxy
            link = clock
        }
        let cadence = motion.cadence
        // A static style/size change needs one redraw, not a running clock.
        if cadence == .paused { drawFrame() }
        schedule(cadence)
    }

    private func schedule(_ cadence: BlossomFrameCadence) {
        guard let link else { return }
        if cadence == .paused {
            link.isPaused = true
            lastUpdate = nil
            return
        }
        if link.preferredFrameRateRange != cadence.range {
            link.preferredFrameRateRange = cadence.range
        }
        if link.isPaused {
            lastUpdate = CACurrentMediaTime()
            link.isPaused = false
        }
    }

    private func advance(to now: CFTimeInterval) {
        guard let lastUpdate else { return }
        let dt = min(max(0, now - lastUpdate), Self.maxElapsedStepSeconds)
        motion.advance(by: dt)
        self.lastUpdate = now
    }

    fileprivate func tick(_ sender: CADisplayLink) {
        advance(to: CACurrentMediaTime())
        drawFrame()
        schedule(motion.cadence)
    }

    func drawFrame() {
        guard let renderer, let metal = layer as? CAMetalLayer,
              let drawable = metal.nextDrawable(), let buffer = renderer.queue.makeCommandBuffer() else { return }
        renderer.encode(
            into: buffer, texture: drawable.texture, size: bounds.size,
            state: motion.presentation, acoustics: motion.acoustics, press: motion.press,
            mood: motion.mood
        )
        buffer.present(drawable)
        buffer.commit()
        drawnFrameCount &+= 1
    }

    /// No Metal or pipeline: retain the exact silhouette and status color,
    /// refreshed only by state/layout changes. Never install a fallback timer.
    private func drawFallback() {
        guard let shape = layer as? CAShapeLayer else { return }
        let state = motion.target
        let contour = BlossomContour(state: state)
        let scale = contour.fitScale(in: bounds.size)
        let points = contour.outline().map {
            CGPoint(x: bounds.midX + CGFloat($0.x) * scale, y: bounds.midY + CGFloat($0.y) * scale)
        }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        let active: NSColor = state.isWorking ? .systemIndigo : (state.isVoiceActive ? .systemCyan : .secondaryLabelColor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.path = path
        shape.fillColor = (state.isMuted || state.isDormant ? NSColor.systemGray : active).cgColor
        shape.strokeColor = NSColor.white.withAlphaComponent(0.78).cgColor
        CATransaction.commit()
    }
}
