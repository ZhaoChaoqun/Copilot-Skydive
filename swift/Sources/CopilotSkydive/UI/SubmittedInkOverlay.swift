import AppKit
import Metal
import MetalKit
import QuartzCore
import simd
import SwiftUI

// MARK: - Uniform Layout (48 bytes, 16-byte aligned)

private struct InkWaveUniforms {
    var resolution: SIMD2<Float>
    var cornerRadius: Float
    var progress: Float
    var time: Float
    var intensity: Float
    var isDark: Float
    var pad: Float
}

// MARK: - Original Procedural Metal Ink Wave Shader

private let submittedInkMSLSource: String = """
#include <metal_stdlib>
using namespace metal;

struct InkWaveUniforms {
    float2 resolution;
    float cornerRadius;
    float progress;
    float time;
    float intensity;
    float isDark;
    float pad;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut inkVertex(uint vid [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = positions[vid] * 0.5 + 0.5;
    return out;
}

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float3 prismSpectrum(float phase) {
    // Cool sky-cyan -> electric azure -> luminous violet -> pearl prism
    float3 c0 = float3(0.14, 0.78, 1.00);
    float3 c1 = float3(0.28, 0.50, 1.00);
    float3 c2 = float3(0.64, 0.36, 1.00);
    float3 c3 = float3(0.12, 0.90, 0.86);
    float t = fract(phase);
    if (t < 0.333) {
        return mix(c0, c1, smoothstep(0.0, 0.333, t));
    } else if (t < 0.666) {
        return mix(c1, c2, smoothstep(0.333, 0.666, t));
    } else {
        return mix(c2, c3, smoothstep(0.666, 1.0, t));
    }
}

fragment float4 inkFragment(VertexOut in [[stage_in]],
                            constant InkWaveUniforms& u [[buffer(0)]]) {
    if (u.intensity <= 0.002) {
        return float4(0.0);
    }

    float2 size = max(u.resolution, float2(2.0));
    float2 px = in.uv * size;
    float2 center = size * 0.5;
    float2 p = px - center;

    float r = clamp(u.cornerRadius, 4.0, min(size.x, size.y) * 0.5);
    float sdf = sdRoundedBox(p, center - float2(1.0), r);

    // Strictly inside the rounded capsule bounds
    float insideMask = 1.0 - smoothstep(-0.75, 0.75, sdf);
    float distFromEdge = max(-sdf, 0.0);

    // Smooth angular flow around the perimeter
    float angle = atan2(p.y, p.x);
    float flowPhase = angle * 0.1591549 + u.time * 0.42;

    // 1) Travelling chromatic rim shimmer (active while thinking/working or on submit)
    float rimWidth = mix(3.5, 9.5, u.intensity);
    float rimBand = exp(-distFromEdge / max(rimWidth, 0.5));
    float hairline = exp(-pow(distFromEdge / 1.45, 2.0));
    float shimmerWave = 0.62 + 0.38 * sin(angle * 2.0 - u.time * 3.8);

    // 2) One-shot radial ink pulse expanding outward when a prompt is submitted
    float pulse = 0.0;
    if (u.progress > 0.0 && u.progress < 1.0) {
        float diag = length(center);
        float waveRadius = u.progress * diag * 1.18;
        float distFromCenter = length(p * float2(0.82, 1.25));
        float band = exp(-pow((distFromCenter - waveRadius) / max(diag * 0.16, 12.0), 2.0));
        float fadeOut = (1.0 - u.progress) * smoothstep(0.0, 0.12, u.progress);
        pulse = band * fadeOut * 0.72;
    }

    float3 spectrum = prismSpectrum(flowPhase + 0.12 * sin(u.time * 1.3));
    float3 pearl = float3(0.92, 0.97, 1.00);
    float3 col = mix(spectrum, pearl, hairline * 0.45);

    // Slightly stronger chroma on light glass so the optical edge reads crisply
    float modeBoost = mix(1.08, 0.96, u.isDark);
    float alpha = (rimBand * 0.34 * shimmerWave + hairline * 0.58 * shimmerWave) * u.intensity * modeBoost
                + pulse * 0.55;
    alpha = clamp(alpha * insideMask, 0.0, 0.88);

    // Premultiplied output for transparent CAMetalLayer
    return float4(col * alpha, alpha);
}
"""

// MARK: - Cached Pipeline State

@MainActor
private final class SubmittedInkPipelineCache {
    static let shared = SubmittedInkPipelineCache()
    private var cache: [UInt64: MTLRenderPipelineState] = [:]

    func pipelineState(for device: MTLDevice) -> MTLRenderPipelineState? {
        let key = device.registryID
        if let existing = cache[key] {
            return existing
        }
        guard let library = try? device.makeLibrary(source: submittedInkMSLSource, options: nil),
              let vFn = library.makeFunction(name: "inkVertex"),
              let fFn = library.makeFunction(name: "inkFragment") else {
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vFn
        desc.fragmentFunction = fFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = false
        guard let state = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }
        cache[key] = state
        return state
    }
}

// MARK: - Renderer

@MainActor
private final class SubmittedInkRenderer: NSObject, MTKViewDelegate {
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private weak var mtkView: MTKView?

    private var cornerRadius: CGFloat = 24
    private var isActive: Bool = false
    private var isDark: Bool = false
    private var lastTrigger: UInt64 = 0

    private var currentIntensity: Float = 0.0
    private var pulseStartTime: CFTimeInterval? = nil
    private var elapsed: Float = 0.0
    private var lastTimestamp: CFTimeInterval = CACurrentMediaTime()

    private let pulseDuration: CFTimeInterval = 0.92

    init?(mtkView: MTKView) {
        guard let device = mtkView.device,
              let queue = device.makeCommandQueue(),
              let pipeline = SubmittedInkPipelineCache.shared.pipelineState(for: device) else {
            return nil
        }
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.mtkView = mtkView
        super.init()
    }

    func update(cornerRadius: CGFloat, isActive: Bool, trigger: UInt64, isDark: Bool) {
        self.cornerRadius = cornerRadius
        self.isActive = isActive
        self.isDark = isDark
        if trigger != lastTrigger {
            lastTrigger = trigger
            pulseStartTime = CACurrentMediaTime()
        }
        let shouldRun = isActive || pulseStartTime != nil || currentIntensity > 0.005
        if shouldRun, let view = mtkView, view.isPaused {
            lastTimestamp = CACurrentMediaTime()
            view.isPaused = false
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastTimestamp, 1.0 / 240.0), 1.0 / 15.0))
        lastTimestamp = now
        elapsed += dt

        let targetIntensity: Float = isActive ? 0.92 : 0.0
        let alphaStep = min(1.0, dt * (isActive ? 6.0 : 4.2))
        currentIntensity += (targetIntensity - currentIntensity) * alphaStep

        var progress: Float = 0.0
        if let start = pulseStartTime {
            let p = Float((now - start) / pulseDuration)
            if p >= 1.0 {
                pulseStartTime = nil
                progress = 0.0
            } else {
                progress = max(0.0, p)
            }
        }

        let drawableSize = view.drawableSize
        guard drawableSize.width >= 2,
              drawableSize.height >= 2,
              let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let scale = Float(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        var uniforms = InkWaveUniforms(
            resolution: SIMD2<Float>(Float(drawableSize.width), Float(drawableSize.height)),
            cornerRadius: Float(cornerRadius) * scale,
            progress: progress,
            time: elapsed,
            intensity: currentIntensity,
            isDark: isDark ? 1.0 : 0.0,
            pad: 0.0
        )

        enc.setRenderPipelineState(pipelineState)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<InkWaveUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()

        if !isActive && pulseStartTime == nil && currentIntensity < 0.004 {
            currentIntensity = 0.0
            view.isPaused = true
        }
    }
}

/// Transparent hit-test-free Metal overlay that renders an organic chromatic ink wave along
/// a rounded glass capsule whenever the user submits a prompt or while the agent is thinking/working.
public struct SubmittedInkOverlayView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme

    public var cornerRadius: CGFloat
    public var isActive: Bool
    public var trigger: UInt64

    public init(cornerRadius: CGFloat = 24, isActive: Bool, trigger: UInt64) {
        self.cornerRadius = cornerRadius
        self.isActive = isActive
        self.trigger = trigger
    }

    public final class Coordinator {
        fileprivate var renderer: SubmittedInkRenderer?
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSView {
        guard let device = MTLCreateSystemDefaultDevice() else {
            let empty = NSView()
            empty.wantsLayer = true
            empty.layer?.backgroundColor = NSColor.clear.cgColor
            return empty
        }
        let view = PassthroughMTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = false
        view.isPaused = !(isActive || trigger > 0)
        view.framebufferOnly = true
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor

        if let renderer = SubmittedInkRenderer(mtkView: view) {
            renderer.update(
                cornerRadius: cornerRadius,
                isActive: isActive,
                trigger: trigger,
                isDark: colorScheme == .dark
            )
            view.delegate = renderer
            context.coordinator.renderer = renderer
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.renderer?.update(
            cornerRadius: cornerRadius,
            isActive: isActive,
            trigger: trigger,
            isDark: colorScheme == .dark
        )
    }
}

private final class PassthroughMTKView: MTKView {
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
