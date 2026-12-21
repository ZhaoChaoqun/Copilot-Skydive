import AppKit
import Metal
import MetalKit
import QuartzCore
import simd
import SwiftUI

// MARK: - Uniform Layout (96 bytes, 16-byte aligned, matches MSL OrbUniforms)

private struct OrbUniforms {
    var time: Float
    var phaseTime: Float
    var audioLevel: Float
    var turbulence: Float
    var resolution: SIMD2<Float>
    var glowIntensity: Float
    var saturation: Float
    var colorA: SIMD4<Float>
    var colorB: SIMD4<Float>
    var colorC: SIMD4<Float>
    var rimColor: SIMD4<Float>
}

// MARK: - Phase Palette Definitions

private struct OrbPalette {
    var colorA: SIMD4<Float>
    var colorB: SIMD4<Float>
    var colorC: SIMD4<Float>
    var rimColor: SIMD4<Float>
    var speed: Float
    var turbulence: Float
    var glowIntensity: Float
    var saturation: Float
    var audioGain: Float

    static func forPhase(_ phase: AgentPhase) -> OrbPalette {
        switch phase {
        case .idle:
            // Pure crystalline sky-blue / glacial pearl (airy Liquid Glass aesthetic)
            return OrbPalette(
                colorA: SIMD4<Float>(0.24, 0.56, 0.98, 1.0),
                colorB: SIMD4<Float>(0.42, 0.84, 1.00, 1.0),
                colorC: SIMD4<Float>(0.90, 0.96, 1.00, 1.0),
                rimColor: SIMD4<Float>(0.84, 0.96, 1.00, 1.0),
                speed: 0.62,
                turbulence: 0.52,
                glowIntensity: 0.52,
                saturation: 0.94,
                audioGain: 0.95
            )
        case .listening:
            // Vivid sky-azure / luminous cyan / pearl pulse reacting strongly to audioLevel
            return OrbPalette(
                colorA: SIMD4<Float>(0.08, 0.48, 1.00, 1.0),
                colorB: SIMD4<Float>(0.14, 0.88, 0.99, 1.0),
                colorC: SIMD4<Float>(0.76, 0.98, 1.00, 1.0),
                rimColor: SIMD4<Float>(0.68, 0.99, 1.00, 1.0),
                speed: 1.28,
                turbulence: 0.88,
                glowIntensity: 0.80,
                saturation: 1.08,
                audioGain: 1.55
            )
        case .thinking:
            // Dynamic aurora violet-magenta-cyan swirl with accelerated internal turbulence
            return OrbPalette(
                colorA: SIMD4<Float>(0.46, 0.16, 0.96, 1.0),
                colorB: SIMD4<Float>(0.93, 0.23, 0.72, 1.0),
                colorC: SIMD4<Float>(0.14, 0.88, 0.98, 1.0),
                rimColor: SIMD4<Float>(0.84, 0.66, 1.00, 1.0),
                speed: 1.90,
                turbulence: 1.32,
                glowIntensity: 0.80,
                saturation: 1.12,
                audioGain: 1.05
            )
        case .working:
            // High-energy aurora violet-magenta-cyan swirl
            return OrbPalette(
                colorA: SIMD4<Float>(0.42, 0.15, 0.98, 1.0),
                colorB: SIMD4<Float>(0.96, 0.22, 0.68, 1.0),
                colorC: SIMD4<Float>(0.10, 0.92, 0.98, 1.0),
                rimColor: SIMD4<Float>(0.78, 0.72, 1.00, 1.0),
                speed: 2.18,
                turbulence: 1.44,
                glowIntensity: 0.86,
                saturation: 1.15,
                audioGain: 1.15
            )
        case .responding:
            // Luminous ice-blue / warm pearl shimmer
            return OrbPalette(
                colorA: SIMD4<Float>(0.28, 0.70, 0.98, 1.0),
                colorB: SIMD4<Float>(0.98, 0.91, 0.84, 1.0),
                colorC: SIMD4<Float>(0.64, 0.89, 1.00, 1.0),
                rimColor: SIMD4<Float>(0.97, 0.97, 1.00, 1.0),
                speed: 1.12,
                turbulence: 0.72,
                glowIntensity: 0.72,
                saturation: 0.88,
                audioGain: 1.25
            )
        case .composing:
            // Calm teal-blue glow
            return OrbPalette(
                colorA: SIMD4<Float>(0.11, 0.40, 0.76, 1.0),
                colorB: SIMD4<Float>(0.14, 0.79, 0.77, 1.0),
                colorC: SIMD4<Float>(0.54, 0.93, 0.89, 1.0),
                rimColor: SIMD4<Float>(0.60, 0.95, 0.95, 1.0),
                speed: 0.78,
                turbulence: 0.58,
                glowIntensity: 0.56,
                saturation: 0.90,
                audioGain: 0.85
            )
        case .muted:
            // Desaturated cool slate glass
            return OrbPalette(
                colorA: SIMD4<Float>(0.35, 0.39, 0.47, 1.0),
                colorB: SIMD4<Float>(0.53, 0.58, 0.65, 1.0),
                colorC: SIMD4<Float>(0.73, 0.77, 0.83, 1.0),
                rimColor: SIMD4<Float>(0.80, 0.84, 0.90, 1.0),
                speed: 0.30,
                turbulence: 0.34,
                glowIntensity: 0.22,
                saturation: 0.16,
                audioGain: 0.20
            )
        }
    }
}

// MARK: - Inline Metal Shading Language Source

private let liquidOrbMSLSource: String = """
#include <metal_stdlib>
using namespace metal;

struct OrbUniforms {
    float time;
    float phaseTime;
    float audioLevel;
    float turbulence;
    float2 resolution;
    float glowIntensity;
    float saturation;
    float4 colorA;
    float4 colorB;
    float4 colorC;
    float4 rimColor;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut orbVertex(uint vid [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = positions[vid];
    return out;
}

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static inline float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);

    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float2x2 rot2(float a) {
    float c = cos(a);
    float s = sin(a);
    return float2x2(c, -s, s, c);
}

static inline float fbm(float2 p) {
    float value = 0.0;
    float amp = 0.52;
    const float2x2 m = float2x2(0.80, -0.60, 0.60, 0.80);
    for (int i = 0; i < 4; ++i) {
        value += amp * valueNoise(p);
        p = m * p * 2.03 + float2(17.1, 31.7);
        amp *= 0.5;
    }
    return value;
}

static inline float2 curlFlow(float2 p, float t) {
    const float eps = 0.04;
    float n1 = fbm(p + float2(0.0, eps) + float2(t * 0.25, -t * 0.18));
    float n2 = fbm(p - float2(0.0, eps) + float2(t * 0.25, -t * 0.18));
    float n3 = fbm(p + float2(eps, 0.0) + float2(-t * 0.19, t * 0.22));
    float n4 = fbm(p - float2(eps, 0.0) + float2(-t * 0.19, t * 0.22));
    float dy = (n1 - n2) / (2.0 * eps);
    float dx = (n3 - n4) / (2.0 * eps);
    return float2(dy, -dx);
}

static inline float3 iridescence(float phase) {
    return 0.5 + 0.5 * cos(6.2831853 * (phase + float3(0.0, 0.33, 0.67)));
}

static inline float3 applySaturation(float3 color, float sat) {
    float luma = dot(color, float3(0.2126, 0.7152, 0.0722));
    return mix(float3(luma), color, sat);
}

fragment float4 orbFragment(VertexOut in [[stage_in]],
                            constant OrbUniforms& u [[buffer(0)]]) {
    float2 p = in.uv;
    float aspect = u.resolution.x / max(u.resolution.y, 1.0);
    p.x *= aspect;

    float minDim = max(min(u.resolution.x, u.resolution.y), 1.0);
    float px = max(2.2 / minDim, 0.012);

    float audio = clamp(u.audioLevel, 0.0, 1.5);
    float pt = u.phaseTime;
    float r = length(p);
    float angle = atan2(p.y, p.x);

    // Subtle organic boundary displacement driven by audioLevel and harmonic swirl
    float wobbleAmp = 0.008 + 0.036 * min(audio, 1.2);
    float wobble = (
        sin(angle * 3.0 + pt * 2.15) * 0.48 +
        cos(angle * 5.0 - pt * 1.65) * 0.32 +
        sin(angle * 2.0 - pt * 1.15) * 0.20
    ) * wobbleAmp;

    float baseRadius = 0.735 + min(audio, 1.2) * 0.030;
    float radius = baseRadius + wobble;

    float sphereMask = 1.0 - smoothstep(radius - px, radius + px, r);

    // Normalized spherical projection
    float2 sp = p / max(radius, 0.001);
    float spLen = length(sp);
    float2 spDir = spLen > 1e-4 ? (sp / spLen) : float2(0.0, 1.0);
    float r2 = dot(sp, sp);
    float z = sqrt(max(1.0 - min(r2, 1.0), 0.0));

    float3 N = normalize(float3(sp.x, sp.y, max(z, 0.001)));
    float3 V = float3(0.0, 0.0, 1.0);
    float ndotv = clamp(dot(N, V), 0.0, 1.0);
    float fresnel = pow(1.0 - ndotv, 2.75);
    float softFresnel = pow(1.0 - ndotv, 1.55);

    // Thick glass lens refraction distortion for internal plasma sampling
    float2 refractUV = sp * (0.76 + 0.28 * (1.0 - z));
    float swirlAngle = pt * 0.45 + (1.0 - min(spLen, 1.0)) * (0.9 + 0.55 * u.turbulence);
    float2 q = rot2(swirlAngle) * refractUV * (1.65 + 0.35 * u.turbulence);

    // Domain-warped FBM + curl plasma ribbons
    float2 curl = curlFlow(q * 0.85, pt * 0.55);
    float2 warpA = float2(
        fbm(q + float2(pt * 0.34, -pt * 0.22)),
        fbm(q + float2(-pt * 0.26, pt * 0.31) + float2(4.2, 1.7))
    );
    float2 warped = q + (warpA - 0.5) * (1.25 + 0.45 * u.turbulence) + curl * (0.28 + 0.18 * audio);
    float plasma1 = fbm(warped + float2(pt * 0.20, pt * 0.14));
    float plasma2 = fbm(warped * 1.55 - float2(pt * 0.32, -pt * 0.28) + float2(plasma1 * 1.4));

    // Silky glowing plasma filament ridge
    float ridge = 1.0 - abs(plasma2 * 2.0 - 1.0);
    float filament = pow(clamp(ridge, 0.0, 1.0), 2.4);

    // Blend phase palette colors through the volumetric flow
    float3 deepBase = u.colorA.rgb * 0.26;
    float3 midPlasma = mix(u.colorA.rgb, u.colorB.rgb, smoothstep(0.18, 0.84, plasma1));
    float3 brightSwirl = mix(midPlasma, u.colorC.rgb, smoothstep(0.32, 0.88, plasma2));

    // Internal depth & audio-reactive luminous core
    float coreGlow = exp(-r2 * 2.35) * (0.34 + 0.58 * min(audio, 1.25));
    float3 interior = mix(deepBase, brightSwirl, 0.58 + 0.34 * z);
    interior += u.colorC.rgb * filament * (0.48 + 0.38 * u.turbulence + 0.42 * audio);
    interior += mix(u.colorB.rgb, u.colorC.rgb, 0.5) * coreGlow;

    // Subtle glass absorption band near inner edge for 3D spherical thickness
    float glassDepthShadow = mix(0.68, 1.0, smoothstep(0.0, 0.55, z));
    interior *= glassDepthShadow;

    // Fresnel rim iridescence
    float iridPhase = angle * 0.1591549 + pt * 0.14 + plasma1 * 0.35;
    float3 spectralRim = mix(u.rimColor.rgb, iridescence(iridPhase), 0.42 * clamp(u.saturation, 0.0, 1.0));
    float3 rimLight = spectralRim * (fresnel * 1.28 + softFresnel * 0.26);

    // Dual specular glass highlights
    // 1) Top-left crisp primary light & caustic crescent
    float3 L1 = normalize(float3(-0.52, 0.64, 0.74));
    float3 H1 = normalize(L1 + V);
    float specTight = pow(max(dot(N, H1), 0.0), 84.0);
    float specBroad = pow(max(dot(N, H1), 0.0), 16.0);

    float topLeftAlign = dot(spDir, normalize(float2(-0.58, 0.72)));
    float crescent = smoothstep(0.35, 0.94, topLeftAlign)
                   * smoothstep(0.56, 0.90, spLen)
                   * (1.0 - smoothstep(0.90, 0.99, spLen));

    float3 topLeftHighlight = float3(1.0, 0.99, 1.0) * (specTight * 1.25 + specBroad * 0.22)
                            + mix(float3(1.0), u.rimColor.rgb, 0.35) * crescent * 0.58;

    // 2) Bottom-right refracted internal bounce light
    float3 L2 = normalize(float3(0.56, -0.62, 0.56));
    float3 H2 = normalize(L2 + V);
    float bounceSpec = pow(max(dot(N, H2), 0.0), 18.0);
    float bottomRightAlign = dot(spDir, normalize(float2(0.58, -0.66)));
    float bounceArc = smoothstep(0.18, 0.94, bottomRightAlign)
                    * smoothstep(0.42, 0.92, spLen)
                    * (1.0 - smoothstep(0.92, 1.00, spLen));
    float3 bounceLight = mix(u.colorB.rgb, u.colorC.rgb, 0.6) * (bounceSpec * 0.45 + bounceArc * 0.55);

    float3 sphereColor = interior + rimLight + topLeftHighlight + bounceLight;
    sphereColor = applySaturation(sphereColor, u.saturation);

    // Filmic soft shoulder to keep highlights crisp & pearlescent without clipping
    sphereColor = sphereColor / (1.0 + sphereColor * 0.26);

    // Soft atmospheric outer halo fading cleanly to 0 before the quad edge
    float distOutside = max(r - radius, 0.0);
    float outerEdge = max(radius + 0.04, 0.985);
    float outerFade = 1.0 - smoothstep(radius, outerEdge, r);
    float haloStrength = exp(-distOutside * 7.8) * outerFade * (u.glowIntensity * (0.58 + 0.55 * min(audio, 1.2)));
    float3 haloColor = applySaturation(mix(u.colorB.rgb, u.rimColor.rgb, 0.45), u.saturation);

    float haloAlpha = clamp(haloStrength * 0.62, 0.0, 0.65);
    float finalAlpha = clamp(sphereMask + (1.0 - sphereMask) * haloAlpha, 0.0, 1.0);

    // Composite premultiplied alpha cleanly for transparent CAMetalLayer
    float3 premulSphere = sphereColor * sphereMask;
    float3 premulHalo = haloColor * haloAlpha * (1.0 - sphereMask);
    float3 premulRGB = max(premulSphere + premulHalo, float3(0.0));

    return float4(premulRGB, finalAlpha);
}
"""

// MARK: - Cached Pipeline State per Metal Device

@MainActor
private final class LiquidOrbPipelineCache {
    static let shared = LiquidOrbPipelineCache()
    private var cache: [UInt64: MTLRenderPipelineState] = [:]

    func pipelineState(for device: MTLDevice) -> MTLRenderPipelineState? {
        let key = device.registryID
        if let existing = cache[key] {
            return existing
        }
        guard let library = try? device.makeLibrary(source: liquidOrbMSLSource, options: nil),
              let vertexFn = library.makeFunction(name: "orbVertex"),
              let fragmentFn = library.makeFunction(name: "orbFragment") else {
            return nil
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.colorAttachments[0].isBlendingEnabled = false

        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }
        cache[key] = state
        return state
    }
}

// MARK: - Transparent MTKView & Fallback NSView

private final class TransparentOrbMTKView: MTKView {
    var preferredDimension: CGFloat

    init(frame frameRect: CGRect, device: MTLDevice?, dimension: CGFloat) {
        self.preferredDimension = dimension
        super.init(frame: frameRect, device: device)
        wantsLayer = true
        enforceTransparency()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: preferredDimension, height: preferredDimension)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceTransparency()
    }

    override func layout() {
        super.layout()
        enforceTransparency()
    }

    private func enforceTransparency() {
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.isOpaque = false
            metalLayer.backgroundColor = NSColor.clear.cgColor
        }
    }
}

private final class FallbackOrbView: NSView {
    var preferredDimension: CGFloat

    init(dimension: CGFloat) {
        self.preferredDimension = dimension
        super.init(frame: CGRect(x: 0, y: 0, width: dimension, height: dimension))
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: preferredDimension, height: preferredDimension)
    }
}

// MARK: - Public LiquidOrbView

/// A 120fps ProMotion-ready volumetric liquid-glass orb rendered via an inline Metal shader.
public struct LiquidOrbView: NSViewRepresentable {
    public var phase: AgentPhase
    public var audioLevel: Float
    public var size: CGFloat

    public init(phase: AgentPhase, audioLevel: Float, size: CGFloat = 34) {
        self.phase = phase
        self.audioLevel = audioLevel
        self.size = size
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(initialPhase: phase, initialAudio: audioLevel)
    }

    public func makeNSView(context: Context) -> NSView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let pipelineState = LiquidOrbPipelineCache.shared.pipelineState(for: device) else {
            return FallbackOrbView(dimension: size)
        }

        let view = TransparentOrbMTKView(
            frame: CGRect(x: 0, y: 0, width: size, height: size),
            device: device,
            dimension: size
        )
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.framebufferOnly = true
        view.autoResizeDrawable = true
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 120

        context.coordinator.configure(commandQueue: commandQueue, pipelineState: pipelineState)
        view.delegate = context.coordinator
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.targetPhase = phase
        context.coordinator.targetAudio = audioLevel

        if let mtkView = nsView as? TransparentOrbMTKView {
            if mtkView.preferredDimension != size {
                mtkView.preferredDimension = size
                mtkView.invalidateIntrinsicContentSize()
            }
        } else if let fallback = nsView as? FallbackOrbView {
            if fallback.preferredDimension != size {
                fallback.preferredDimension = size
                fallback.invalidateIntrinsicContentSize()
            }
        }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }

    // MARK: - MTKViewDelegate Coordinator

    public final class Coordinator: NSObject, MTKViewDelegate {
        fileprivate var targetPhase: AgentPhase
        fileprivate var targetAudio: Float

        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?

        private var lastFrameTimestamp: CFTimeInterval = CACurrentMediaTime()
        private var elapsedTime: Float = 0.0
        private var phaseTime: Float = 0.0

        private var currentAudio: Float
        private var currentColorA: SIMD4<Float>
        private var currentColorB: SIMD4<Float>
        private var currentColorC: SIMD4<Float>
        private var currentRim: SIMD4<Float>
        private var currentSpeed: Float
        private var currentTurbulence: Float
        private var currentGlow: Float
        private var currentSaturation: Float

        init(initialPhase: AgentPhase, initialAudio: Float) {
            self.targetPhase = initialPhase
            self.targetAudio = initialAudio

            let palette = OrbPalette.forPhase(initialPhase)
            self.currentAudio = max(0, min(initialAudio * palette.audioGain, 1.5))
            self.currentColorA = palette.colorA
            self.currentColorB = palette.colorB
            self.currentColorC = palette.colorC
            self.currentRim = palette.rimColor
            self.currentSpeed = palette.speed
            self.currentTurbulence = palette.turbulence
            self.currentGlow = palette.glowIntensity
            self.currentSaturation = palette.saturation
            super.init()
        }

        func configure(commandQueue: MTLCommandQueue, pipelineState: MTLRenderPipelineState) {
            self.commandQueue = commandQueue
            self.pipelineState = pipelineState
            self.lastFrameTimestamp = CACurrentMediaTime()
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            // Resolution is passed dynamically per-frame via OrbUniforms.
        }

        public func draw(in view: MTKView) {
            guard let commandQueue = commandQueue,
                  let pipelineState = pipelineState,
                  view.drawableSize.width > 0,
                  view.drawableSize.height > 0,
                  let renderPassDescriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
                return
            }

            let now = CACurrentMediaTime()
            let rawDT = Float(now - lastFrameTimestamp)
            lastFrameTimestamp = now
            let dt = min(max(rawDT, 1.0 / 240.0), 1.0 / 20.0)

            let targetPalette = OrbPalette.forPhase(targetPhase)

            // Smooth exponential interpolation for palette and motion dynamics
            let paletteAlpha = 1.0 - exp(-dt * 5.2)
            currentColorA = mix(currentColorA, targetPalette.colorA, t: paletteAlpha)
            currentColorB = mix(currentColorB, targetPalette.colorB, t: paletteAlpha)
            currentColorC = mix(currentColorC, targetPalette.colorC, t: paletteAlpha)
            currentRim = mix(currentRim, targetPalette.rimColor, t: paletteAlpha)
            currentSpeed += (targetPalette.speed - currentSpeed) * paletteAlpha
            currentTurbulence += (targetPalette.turbulence - currentTurbulence) * paletteAlpha
            currentGlow += (targetPalette.glowIntensity - currentGlow) * paletteAlpha
            currentSaturation += (targetPalette.saturation - currentSaturation) * paletteAlpha

            // Fast attack / silky decay for audio responsiveness
            let scaledTargetAudio = max(0.0, min(targetAudio * targetPalette.audioGain, 1.5))
            let audioRate: Float = scaledTargetAudio > currentAudio ? 24.0 : 8.5
            let audioAlpha = 1.0 - exp(-dt * audioRate)
            currentAudio += (scaledTargetAudio - currentAudio) * audioAlpha

            elapsedTime += dt
            phaseTime += dt * (currentSpeed + currentAudio * 0.45)

            var uniforms = OrbUniforms(
                time: elapsedTime,
                phaseTime: phaseTime,
                audioLevel: currentAudio,
                turbulence: currentTurbulence,
                resolution: SIMD2<Float>(Float(view.drawableSize.width), Float(view.drawableSize.height)),
                glowIntensity: currentGlow,
                saturation: currentSaturation,
                colorA: currentColorA,
                colorB: currentColorB,
                colorC: currentColorC,
                rimColor: currentRim
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<OrbUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private func mix(_ a: SIMD4<Float>, _ b: SIMD4<Float>, t: Float) -> SIMD4<Float> {
            a + (b - a) * t
        }
    }
}
