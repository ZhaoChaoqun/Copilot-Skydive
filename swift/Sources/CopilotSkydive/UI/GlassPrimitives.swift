import AppKit
import SwiftUI

/// Adaptive semantic color palette tuned for true translucent macOS 26/27 Liquid Glass
/// across both Light and Dark system appearances.
public struct GlassPalette: Sendable {
    public let isDark: Bool

    public init(_ colorScheme: ColorScheme) {
        self.isDark = (colorScheme == .dark)
    }

    // MARK: - Typography
    public var primaryText: Color {
        isDark
            ? Color.white.opacity(0.95)
            : Color(red: 0.06, green: 0.08, blue: 0.13).opacity(0.94)
    }

    public var secondaryText: Color {
        isDark
            ? Color.white.opacity(0.68)
            : Color(red: 0.13, green: 0.17, blue: 0.25).opacity(0.72)
    }

    public var tertiaryText: Color {
        isDark
            ? Color.white.opacity(0.45)
            : Color(red: 0.16, green: 0.20, blue: 0.30).opacity(0.50)
    }

    public var placeholderText: Color {
        isDark
            ? Color.white.opacity(0.52)
            : Color(red: 0.35, green: 0.37, blue: 0.42).opacity(0.84)
    }

    public var iconPrimary: Color {
        isDark
            ? Color.white.opacity(0.92)
            : Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.88)
    }

    public var iconMuted: Color {
        isDark
            ? Color.white.opacity(0.58)
            : Color(red: 0.16, green: 0.20, blue: 0.28).opacity(0.62)
    }

    // MARK: - Controls & Dividers
    public var controlFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.055)
    }

    public var controlHoverFill: Color {
        isDark ? Color.white.opacity(0.19) : Color.black.opacity(0.105)
    }

    public var controlBorder: Color {
        isDark ? Color.white.opacity(0.17) : Color.black.opacity(0.09)
    }

    public var hairline: Color {
        isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)
    }

    public var inputFieldFill: Color {
        isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.44)
    }

    public var inputFieldBorder: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.10)
    }

    public var chipHoverFill: Color {
        isDark ? Color.white.opacity(0.16) : Color.white.opacity(0.58)
    }

    public var rowSurfaceFill: Color {
        isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.34)
    }

    // MARK: - Semantic Accents (contrast-balanced for both Light & Dark Liquid Glass)
    public var accentBlue: Color {
        isDark
            ? Color(red: 0.30, green: 0.74, blue: 1.00)
            : Color(red: 0.04, green: 0.44, blue: 0.96)
    }

    public var accentCyan: Color {
        isDark
            ? Color(red: 0.16, green: 0.86, blue: 0.99)
            : Color(red: 0.00, green: 0.54, blue: 0.78)
    }

    public var accentGreen: Color {
        isDark
            ? Color(red: 0.22, green: 0.88, blue: 0.56)
            : Color(red: 0.06, green: 0.58, blue: 0.31)
    }

    public var accentViolet: Color {
        isDark
            ? Color(red: 0.68, green: 0.52, blue: 1.00)
            : Color(red: 0.43, green: 0.22, blue: 0.86)
    }

    public var accentCoral: Color {
        isDark
            ? Color(red: 1.00, green: 0.42, blue: 0.44)
            : Color(red: 0.84, green: 0.20, blue: 0.24)
    }

    public var accentAmber: Color {
        isDark
            ? Color(red: 1.00, green: 0.76, blue: 0.26)
            : Color(red: 0.78, green: 0.48, blue: 0.00)
    }

    public var focusRing: Color {
        Color(red: 0.25, green: 0.56, blue: 0.98).opacity(isDark ? 0.92 : 0.86)
    }

    public var stopCircleFill: Color {
        isDark ? Color.white.opacity(0.95) : Color(red: 0.07, green: 0.08, blue: 0.10)
    }

    public var stopSquareFill: Color {
        isDark ? Color(red: 0.07, green: 0.08, blue: 0.10) : Color.white
    }

    // MARK: - Glass Specular Rim & Ambient Shadow
    public var rimTopLeading: Color {
        isDark ? Color.white.opacity(0.42) : Color.white.opacity(0.86)
    }

    public var rimMid: Color {
        isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.32)
    }

    public var rimBottomTrailing: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.11)
    }

    public var subtleVeilColors: [Color] {
        if isDark {
            return [
                Color(red: 0.09, green: 0.11, blue: 0.17).opacity(0.18),
                Color(red: 0.06, green: 0.08, blue: 0.13).opacity(0.24)
            ]
        } else {
            return [
                Color.white.opacity(0.26),
                Color(red: 0.94, green: 0.97, blue: 1.00).opacity(0.16)
            ]
        }
    }

    public var ambientShadowColor: Color {
        isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.16)
    }

    public var contactShadowColor: Color {
        isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.08)
    }
}

/// Native macOS 26/27 Liquid Glass surface (`NSGlassEffectView`) adapting automatically
/// to the system Light/Dark appearance, with graceful `NSVisualEffectView` fallback on macOS 15.
public struct LiquidGlassBackground: NSViewRepresentable {
    public var cornerRadius: CGFloat
    public var tintColor: NSColor?
    public var clearStyle: Bool
    public var interactive: Bool

    public init(
        cornerRadius: CGFloat = 24,
        tintColor: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.tintColor = tintColor
        self.clearStyle = clearStyle
        self.interactive = interactive
    }

    public func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            // Nil appearance lets NSGlassEffectView track macOS Light/Dark system appearance natively.
            glass.appearance = nil
            glass.wantsLayer = true
            glass.layer?.cornerCurve = .continuous
            glass.cornerRadius = cornerRadius
            glass.tintColor = tintColor
            glass.style = clearStyle ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = interactive
            }
            return glass
        } else {
            let v = NSVisualEffectView()
            v.appearance = nil
            v.material = .popover
            v.blendingMode = .behindWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = cornerRadius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
            return v
        }
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *), let glass = nsView as? NSGlassEffectView {
            glass.appearance = nil
            glass.wantsLayer = true
            glass.layer?.cornerCurve = .continuous
            glass.cornerRadius = cornerRadius
            glass.tintColor = tintColor
            glass.style = clearStyle ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = interactive
            }
        } else if let v = nsView as? NSVisualEffectView {
            v.appearance = nil
            v.wantsLayer = true
            v.layer?.cornerRadius = cornerRadius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
        }
    }
}

/// View modifier applying true adaptive translucent macOS 26/27 Liquid Glass refraction,
/// crisp specular hairline rim, and subtle dual-layer elevation shadow.
public struct LiquidGlassPlatterModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat
    public var tint: NSColor?
    public var clearStyle: Bool
    public var interactive: Bool
    public var shadowScale: CGFloat = 1.0

    public func body(content: Content) -> some View {
        let palette = GlassPalette(colorScheme)
        let s = max(0.0, shadowScale)
        content
            .background(
                ZStack {
                    LiquidGlassBackground(
                        cornerRadius: cornerRadius,
                        tintColor: tint,
                        clearStyle: clearStyle,
                        interactive: interactive
                    )
                    // Whisper-thin optical veil preserves full Liquid Glass refraction while stabilizing text contrast.
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: palette.subtleVeilColors,
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                palette.rimTopLeading,
                                palette.rimMid,
                                Color.clear,
                                palette.rimBottomTrailing
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: s < 0.7 ? 0.85 : 1.0
                    )
            )
            .shadow(color: palette.contactShadowColor, radius: 4 * s, x: 0, y: 1.5 * s)
            .shadow(color: palette.ambientShadowColor, radius: 20 * s, x: 0, y: 10 * s)
    }
}

public extension View {
    func liquidGlassPlatter(
        cornerRadius: CGFloat = 24,
        tint: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true,
        shadowScale: CGFloat = 1.0
    ) -> some View {
        modifier(LiquidGlassPlatterModifier(
            cornerRadius: cornerRadius,
            tint: tint,
            clearStyle: clearStyle,
            interactive: interactive,
            shadowScale: shadowScale
        ))
    }

    func skydiveLiquidGlass(
        cornerRadius: CGFloat = 22,
        tint: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true,
        focusRing: Bool = false,
        includeShadow: Bool = true
    ) -> some View {
        modifier(SkydiveLiquidGlassModifier(
            cornerRadius: cornerRadius,
            tint: tint,
            clearStyle: clearStyle,
            interactive: interactive,
            focusRing: focusRing,
            includeShadow: includeShadow
        ))
    }
}

/// Frosted Liquid Glass surface faithful to original ChatGPT Skydive / MiniSkydive capsules & micro-pills,
/// with optional crisp 2.1pt blue focus ring when typing.
public struct SkydiveLiquidGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat
    public var tint: NSColor?
    public var clearStyle: Bool
    public var interactive: Bool
    public var focusRing: Bool
    public var includeShadow: Bool

    public init(
        cornerRadius: CGFloat = 22,
        tint: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true,
        focusRing: Bool = false,
        includeShadow: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.clearStyle = clearStyle
        self.interactive = interactive
        self.focusRing = focusRing
        self.includeShadow = includeShadow
    }

    @ViewBuilder
    public func body(content: Content) -> some View {
        let palette = GlassPalette(colorScheme)
        let veilColors: [Color] = palette.isDark
            ? [
                Color(red: 0.10, green: 0.12, blue: 0.16).opacity(0.28),
                Color(red: 0.07, green: 0.09, blue: 0.13).opacity(0.34)
            ]
            : [
                Color.white.opacity(0.58),
                Color(red: 0.96, green: 0.97, blue: 0.99).opacity(0.46)
            ]

        let surface = content
            .background(
                ZStack {
                    LiquidGlassBackground(
                        cornerRadius: cornerRadius,
                        tintColor: tint,
                        clearStyle: clearStyle,
                        interactive: interactive
                    )
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: veilColors,
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: focusRing
                                ? [palette.focusRing, palette.focusRing]
                                : [palette.rimTopLeading, palette.rimMid, Color.clear, palette.rimBottomTrailing],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: focusRing ? 2.1 : 0.95
                    )
            )

        if includeShadow {
            surface
                .shadow(color: palette.contactShadowColor, radius: 3.5, x: 0, y: 1.5)
                .shadow(color: palette.ambientShadowColor, radius: 16, x: 0, y: 7)
        } else {
            surface
        }
    }
}

// MARK: - Shared Agent Pointer & 2-State Scheme B1 Crystal Orb

/// Shared luminous macOS-native glass pointer arrow shape.
/// Tip vertex sits precisely at `(0, 0)` so hotspot math is subpixel-exact.
public struct AgentPointerArrowShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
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

/// Shared luminous blue glass virtual pointer used by `AgentCursorPanel`.
public struct SkydiveBluePointerArrowView: View {
    public var width: CGFloat
    public var height: CGFloat
    public var clickGlowOpacity: Double
    public var outerContrastOpacity: Double

    public init(
        width: CGFloat = 22,
        height: CGFloat = 26,
        clickGlowOpacity: Double = 0.0,
        outerContrastOpacity: Double = 0.28
    ) {
        self.width = width
        self.height = height
        self.clickGlowOpacity = clickGlowOpacity
        self.outerContrastOpacity = outerContrastOpacity
    }

    public var body: some View {
        let scale = max(0.5, height / 26.0)
        let arrowGradient = LinearGradient(
            stops: [
                .init(color: Color(red: 0.06, green: 0.28, blue: 0.80), location: 0.00), // #0F47CC
                .init(color: Color(red: 0.14, green: 0.64, blue: 0.98), location: 0.52), // #24A3FA
                .init(color: Color(red: 0.86, green: 0.97, blue: 1.00), location: 1.00)  // #DBF7FF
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

        ZStack {
            // Subtle outer dark contrast halo so pointer stays razor-sharp on bright light windows & glowing orbs
            AgentPointerArrowShape()
                .stroke(
                    Color.black.opacity(outerContrastOpacity),
                    style: StrokeStyle(lineWidth: 3.0 * scale, lineCap: .round, lineJoin: .round)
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
                            style: StrokeStyle(lineWidth: 1.5 * scale, lineCap: .round, lineJoin: .round)
                        )
                )
        }
        .frame(width: width, height: height)
        .shadow(color: Color.black.opacity(0.26), radius: 2.5 * scale, x: 0, y: 1.5 * scale)
        .shadow(color: Color.black.opacity(0.20), radius: 7 * scale, x: 0, y: 4 * scale)
        .shadow(
            color: Color(red: 0.14, green: 0.68, blue: 0.98).opacity(0.28 + clickGlowOpacity * 0.44),
            radius: (6 + CGFloat(clickGlowOpacity) * 4) * scale,
            x: 0,
            y: 1 * scale
        )
    }
}

/// Strict 2-state visual identity for the Scheme B1 pure-alpha floating crystal orb
/// (Idle and Composing use the Liquid Glass input capsule rather than an orb).
public enum SkydiveOrbState: String, CaseIterable, Equatable, Sendable {
    case listening
    case working

    public var resourceName: String {
        switch self {
        case .listening:
            return "skydive_listening"
        case .working:
            return "skydive_responding"
        }
    }

    public var resourceExtension: String { "png" }
}

/// Cached resource loader for the 2 Scheme B1 pure-alpha PNG crystal orb textures.
/// Searches `Contents/Resources/CopilotSkydive_CopilotSkydive.bundle` first (for signed `.app` bundles)
/// and falls back to SwiftPM's `Bundle.module` (for `swift test` / CLI runs).
public enum SkydiveOrbAssets {
    private static let bundleName = "CopilotSkydive_CopilotSkydive"

    private static let cacheLock = NSLock()
    private static var imageCache: [SkydiveOrbState: NSImage] = [:]

    public static func resolveResourceBundle() -> Bundle {
        if let appResBundleURL = Bundle.main.url(forResource: bundleName, withExtension: "bundle"),
           let bundle = Bundle(url: appResBundleURL) {
            return bundle
        }
        return Bundle.module
    }

    public static func imageURL(for orbState: SkydiveOrbState) -> URL? {
        let bundle = resolveResourceBundle()
        if let url = bundle.url(forResource: orbState.resourceName, withExtension: orbState.resourceExtension) {
            return url
        }
        return Bundle.main.url(forResource: orbState.resourceName, withExtension: orbState.resourceExtension)
    }

    public static func image(for orbState: SkydiveOrbState) -> NSImage? {
        cacheLock.lock()
        if let cached = imageCache[orbState] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let url = imageURL(for: orbState),
              let loaded = NSImage(contentsOf: url) else {
            return nil
        }

        cacheLock.lock()
        imageCache[orbState] = loaded
        cacheLock.unlock()
        return loaded
    }
}

/// Hover overlay glyph & tooltip mapping for the 2-state B1 crystal orb (including Muted listening).
public struct SkydiveOrbHoverPresentation: Equatable, Sendable {
    public let systemName: String
    public let helpText: String

    public static func resolve(
        for orbState: SkydiveOrbState,
        isMuted: Bool = false,
        hotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    ) -> SkydiveOrbHoverPresentation {
        switch orbState {
        case .listening:
            if isMuted {
                return SkydiveOrbHoverPresentation(
                    systemName: "stop.fill",
                    helpText: "语音已静音 · 点击停止语音 (\(hotkeyLabel))"
                )
            }
            return SkydiveOrbHoverPresentation(
                systemName: "stop.fill",
                helpText: "点击停止语音 (\(hotkeyLabel))"
            )
        case .working:
            return SkydiveOrbHoverPresentation(
                systemName: "stop.fill",
                helpText: "点击中断当前任务 (双击 Esc)"
            )
        }
    }
}

/// Pure, testable visual specification for the B1 crystal orb across Listening, Muted, and Working states.
public struct SkydiveOrbVisualStyle: Equatable, Sendable {
    public let saturation: Double
    public let opacity: Double
    public let showsAcousticRipple: Bool
    public let showsMutedBadge: Bool
    public let reactsToAudioLevel: Bool

    public static let haloDiameterRatio: CGFloat = 1.40
    public static let maxListeningMotionScale: CGFloat = 1.085
    public static let hoverInteractiveScale: CGFloat = 1.05

    /// Maximum radial reach (from orb center) of the ambient halo under Listening + Hover + peak RMS (1.0).
    public static func maxHaloRadius(forOrbDiameter orbDiameter: CGFloat) -> CGFloat {
        (orbDiameter * haloDiameterRatio * 0.5) * maxListeningMotionScale * hoverInteractiveScale
    }

    public static func resolve(for orbState: SkydiveOrbState, isMuted: Bool) -> SkydiveOrbVisualStyle {
        switch orbState {
        case .listening:
            if isMuted {
                return SkydiveOrbVisualStyle(
                    saturation: 0.18,
                    opacity: 0.66,
                    showsAcousticRipple: false,
                    showsMutedBadge: true,
                    reactsToAudioLevel: false
                )
            }
            return SkydiveOrbVisualStyle(
                saturation: 1.0,
                opacity: 1.0,
                showsAcousticRipple: true,
                showsMutedBadge: false,
                reactsToAudioLevel: true
            )
        case .working:
            return SkydiveOrbVisualStyle(
                saturation: 1.0,
                opacity: 1.0,
                showsAcousticRipple: false,
                showsMutedBadge: false,
                reactsToAudioLevel: false
            )
        }
    }
}

/// Lightweight exponential moving average (EMA) smoother for real-time mic RMS.
/// Replaces 50Hz `onChange(of: audioLevel) { withAnimation(...) }` calls with an allocation-free step.
public final class SkydiveAudioLevelEMA {
    public private(set) var smoothed: Double
    public let alpha: Double

    public init(initial: Double = 0.0, alpha: Double = 0.25) {
        self.smoothed = min(max(initial, 0.0), 1.0)
        self.alpha = min(max(alpha, 0.01), 1.0)
    }

    @discardableResult
    public func step(toward rawTarget: Float) -> Double {
        let clamped = Double(min(max(rawTarget, 0.0), 1.0))
        smoothed += (clamped - smoothed) * alpha
        if abs(clamped - smoothed) < 0.001 {
            smoothed = clamped
        }
        return smoothed
    }

    public func reset(to value: Double = 0.0) {
        smoothed = min(max(value, 0.0), 1.0)
    }
}

/// Pure, unit-testable `TimelineView` frame-rate scheduler for `SkydiveOrbView`.
/// Keeps smooth 30fps animation during active `.working`, hover, and live speech energy,
/// throttles low-level ambient tail decay to 8fps, and pauses completely (`0 FPS`) when
/// muted, silent, or dormant — waking instantly on the first frame audio rises or work begins.
public enum SkydiveOrbRenderCadence: Equatable, Sendable {
    case paused
    case fps(Double)

    public static let activeFPS: Double = 30.0
    public static let quietBreathingFPS: Double = 8.0
    public static let liveSpeechAudioThreshold: Float = 0.015
    public static let silencePauseAudioThreshold: Float = AudioMeterModel.silenceDeadbandThreshold

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var minimumInterval: TimeInterval? {
        switch self {
        case .paused:
            return nil
        case .fps(let rate):
            return 1.0 / max(1.0, rate)
        }
    }

    public static func resolve(
        orbState: SkydiveOrbState,
        isMuted: Bool,
        isHovered: Bool,
        audioLevel: Float,
        isDormant: Bool = false
    ) -> SkydiveOrbRenderCadence {
        switch orbState {
        case .working:
            return .fps(activeFPS)
        case .listening:
            if isMuted {
                return .paused
            }
            let level = audioLevel.isFinite ? max(0.0, audioLevel) : 0.0
            if isHovered || level >= liveSpeechAudioThreshold {
                return .fps(activeFPS)
            }
            if isDormant || level < silencePauseAudioThreshold {
                return .paused
            }
            return .fps(quietBreathingFPS)
        }
    }

    /// Resolves the smoothed orb audio level for a timeline tick, unconditionally resetting the EMA
    /// smoother to `0.0` whenever `reactsToAudioLevel == false` or `cadence.isPaused` so muted/silent/dormant
    /// states never leave a frozen partial halo or acoustic ripple ring.
    public static func resolveSmoothedAudioLevel(
        smoother: SkydiveAudioLevelEMA,
        targetAudio: Float,
        reactsToAudioLevel: Bool,
        cadence: SkydiveOrbRenderCadence
    ) -> Double {
        guard reactsToAudioLevel, !cadence.isPaused else {
            smoother.reset(to: 0.0)
            return 0.0
        }
        return smoother.step(toward: targetAudio)
    }
}

/// Pure Alpha-Extracted 2-State Floating Crystal Orb (Scheme B1 — cross-platform RGBA PNGs, zero black frame/platter):
/// - Mounts ONLY when in active orb mode (Listening / Muted / Working); Idle & Composing capsules run at 0fps.
/// - Mounts the 2 alpha-extracted 512×512 RGBA PNG textures (`skydive_listening.png`, `skydive_responding.png`)
///   simultaneously in a stacked ZStack for zero-glitch 0.30s crossfade + spring morph.
/// - Listening: EMA-smoothed mic RMS pulse (`1.00 -> 1.085`) + translucent cyan-blue concentric acoustic ripple ring;
///   pauses `TimelineView` (`0 FPS`) during silent/dormant idle and wakes immediately when audio rises.
/// - Muted (`state == .listening && isMuted`): static (`0 FPS`), desaturated (`0.18`), gently dimmed (`0.66`), quiet
///   halo with zero audio bounce, plus a compact `mic.slash.fill` badge at the bottom-right corner inside safe bounds.
/// - Working: lifted 3D liquid-glass ribbon sculpture continuously rotating (`360° / ~9.5s` at 30fps) with soft
///   blue-violet aura; rotation continues smoothly during fade-out without snapping back to 0°.
/// - Hover: `1.05×` micro-lift + compact translucent center affordance glyph (`stop.fill`).
public struct SkydiveOrbView: View {
    public var state: SkydiveOrbState
    public var isMuted: Bool
    public var audioLevel: Float
    public var isHovering: Bool
    public var isPressed: Bool
    public var isDormant: Bool
    public var size: CGFloat

    @State private var audioSmoother = SkydiveAudioLevelEMA(alpha: 0.25)

    public init(
        state: SkydiveOrbState,
        isMuted: Bool = false,
        audioLevel: Float = 0,
        isHovering: Bool = false,
        isPressed: Bool = false,
        isDormant: Bool = false,
        size: CGFloat = 68
    ) {
        self.state = state
        self.isMuted = isMuted
        self.audioLevel = audioLevel
        self.isHovering = isHovering
        self.isPressed = isPressed
        self.isDormant = isDormant
        self.size = size
    }

    private var visualStyle: SkydiveOrbVisualStyle {
        SkydiveOrbVisualStyle.resolve(for: state, isMuted: isMuted)
    }

    private var haloColor: Color {
        switch state {
        case .listening:
            return isMuted
                ? Color(red: 0.56, green: 0.60, blue: 0.68)
                : Color(red: 0.16, green: 0.78, blue: 1.00)
        case .working:
            return Color(red: 0.42, green: 0.50, blue: 1.00)
        }
    }

    private var renderCadence: SkydiveOrbRenderCadence {
        SkydiveOrbRenderCadence.resolve(
            orbState: state,
            isMuted: isMuted,
            isHovered: isHovering,
            audioLevel: audioLevel,
            isDormant: isDormant
        )
    }

    public var body: some View {
        let style = visualStyle
        let cadence = renderCadence
        let hoverPresentation = SkydiveOrbHoverPresentation.resolve(for: state, isMuted: isMuted)
        let interactiveScale: CGFloat = isPressed ? 0.94 : (isHovering ? SkydiveOrbVisualStyle.hoverInteractiveScale : 1.0)
        let mutedBadgeDiameter: CGFloat = max(18, round(size * 0.29))
        let schedule = AnimationTimelineSchedule.animation(
            minimumInterval: cadence.minimumInterval ?? (1.0 / SkydiveOrbRenderCadence.quietBreathingFPS),
            paused: cadence.isPaused
        )

        TimelineView(schedule) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let targetAudio: Float = style.reactsToAudioLevel ? audioLevel : 0.0
            let rms: Double = SkydiveOrbRenderCadence.resolveSmoothedAudioLevel(
                smoother: audioSmoother,
                targetAudio: targetAudio,
                reactsToAudioLevel: style.reactsToAudioLevel,
                cadence: cadence
            )

            // Listening (live active): gentle ambient breath + EMA-smoothed RMS pulse (1.00 -> 1.085)
            // Listening (muted / paused silent / dormant): calm static 1.0 stillness (0 FPS)
            // Working: subtle energized breath (0.985 <-> 1.015)
            let stateMotionScale: CGFloat = {
                switch state {
                case .listening:
                    if isMuted || cadence.isPaused {
                        return 1.0
                    }
                    return CGFloat(1.0 + 0.010 * sin(t * 2.2) + min(0.075, rms * 0.085))
                case .working:
                    return CGFloat(1.0 + 0.015 * sin(t * 2.8))
                }
            }()

            // Continuous ~9.5s/revolution rotation (38°/s); runs continuously so exiting Working
            // crossfades smoothly without snapping back to 0°.
            let ribbonRotationDegrees = (t * 38.0).truncatingRemainder(dividingBy: 360.0)
            let workingPulse = 0.5 + 0.5 * sin(t * 2.4)

            ZStack {
                // 1. Soft state-tinted ambient light aura (no hard circle frame)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                haloColor.opacity(
                                    state == .working
                                        ? (0.26 + 0.08 * workingPulse)
                                        : (isMuted ? 0.10 : (0.22 + rms * 0.18))
                                ),
                                haloColor.opacity(0.0)
                            ],
                            center: .center,
                            startRadius: size * 0.18,
                            endRadius: size * 0.70
                        )
                    )
                    .frame(
                        width: size * SkydiveOrbVisualStyle.haloDiameterRatio,
                        height: size * SkydiveOrbVisualStyle.haloDiameterRatio
                    )
                    .allowsHitTesting(false)

                // 2. Translucent cyan-blue acoustic ripple ring expanding with EMA-smoothed mic RMS
                Circle()
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color(red: 0.38, green: 0.90, blue: 1.00).opacity(0.66),
                                Color(red: 0.52, green: 0.64, blue: 1.00).opacity(0.30)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.2
                    )
                    .frame(width: size * 1.06, height: size * 1.06)
                    .scaleEffect(1.0 + CGFloat(rms) * 0.16)
                    .opacity(style.showsAcousticRipple ? (0.25 + rms * 0.55) : 0.0)
                    .allowsHitTesting(false)

                // 3. Stacked alpha-extracted 3D crystal PNG layers (zero black backdrop, zero border)
                ZStack {
                    // Layer A: Listening — crystal core + translucent glowing concentric ripples (desaturated/dimmed when muted)
                    orbTextureLayer(for: .listening)
                        .scaledToFit()
                        .frame(width: size * 1.14, height: size * 1.14)
                        .saturation(style.saturation)
                        .scaleEffect(state == .listening ? CGFloat(1.0 + rms * 0.05) : 0.92)
                        .opacity(state == .listening ? style.opacity : 0.0)

                    // Layer B: Working — lifted 3D liquid-glass ribbon knot rotating smoothly at ~9.5s/rev
                    orbTextureLayer(for: .working)
                        .scaledToFit()
                        .frame(width: size * 1.08, height: size * 1.08)
                        .rotationEffect(.degrees(ribbonRotationDegrees))
                        .scaleEffect(state == .working ? 1.0 : 0.90)
                        .opacity(state == .working ? 1.0 : 0.0)
                }
                .shadow(color: Color.black.opacity(isMuted && state == .listening ? 0.12 : 0.18), radius: 5, x: 0, y: 3)
                .shadow(
                    color: (state == .working
                        ? Color(red: 0.28, green: 0.44, blue: 0.98)
                        : (isMuted
                            ? Color(red: 0.46, green: 0.50, blue: 0.58)
                            : Color(red: 0.22, green: 0.52, blue: 0.96))).opacity(isMuted && state == .listening ? 0.12 : 0.22),
                    radius: 12,
                    x: 0,
                    y: 4
                )

                // 4. Compact translucent hover center affordance glyph (`stop.fill`)
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.24))
                        .frame(width: size * 0.54, height: size * 0.54)
                    Image(systemName: hoverPresentation.systemName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .shadow(color: Color.black.opacity(0.35), radius: 2, y: 1)
                }
                .opacity(isHovering ? 1.0 : 0.0)
                .scaleEffect(isHovering ? 1.0 : 0.82)
                .allowsHitTesting(false)
            }
            .frame(width: size, height: size)
            .scaleEffect(stateMotionScale * interactiveScale)
            .overlay(alignment: .bottomTrailing) {
                if style.showsMutedBadge {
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
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                }
            }
        }
        .animation(.easeInOut(duration: 0.30), value: state)
        .animation(.easeInOut(duration: 0.22), value: isMuted)
        .animation(.spring(response: 0.22, dampingFraction: 0.76), value: isHovering)
        .animation(.spring(response: 0.16, dampingFraction: 0.72), value: isPressed)
    }

    @ViewBuilder
    private func orbTextureLayer(for orbState: SkydiveOrbState) -> some View {
        if let nsImage = SkydiveOrbAssets.image(for: orbState) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
        } else {
            // Defensive procedural fallback if resources are unavailable in an unconventional test harness
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            haloColor.opacity(0.85),
                            Color(red: 0.08, green: 0.12, blue: 0.22)
                        ],
                        center: UnitPoint(x: 0.35, y: 0.30),
                        startRadius: 2,
                        endRadius: size * 0.55
                    )
                )
        }
    }
}

/// 4-dot vertical reactive audio level meter shown inside the focused `Talk or type` capsule.
/// Driven directly by `audioLevel` with zero `TimelineView` so Composing remains 0fps when quiet.
public struct SkydiveAudioDotsView: View {
    @Environment(\.colorScheme) private var colorScheme
    public var audioLevel: Float
    public var active: Bool

    public init(audioLevel: Float, active: Bool = true) {
        self.audioLevel = audioLevel
        self.active = active
    }

    private let barWeights: [Double] = [0.62, 1.0, 0.84, 0.52]

    public var body: some View {
        let palette = GlassPalette(colorScheme)
        let rms = active ? Double(min(max(audioLevel, 0), 1.0)) : 0.0
        HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { idx in
                let weight = barWeights[idx]
                let h = 3.2 + (active ? (rms * 10.5 * weight + (rms > 0.03 ? 1.2 * weight : 0)) : 0)
                Capsule()
                    .fill(palette.iconPrimary.opacity(active ? 0.82 : 0.35))
                    .frame(width: 3.0, height: min(14.0, max(3.0, h)))
            }
        }
        .frame(height: 16)
    }
}

/// Solid high-contrast circular Stop button with rounded inner square (black/white in Light, white/black in Dark).
public struct SkydiveStopCircleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    public var diameter: CGFloat
    public var helpText: String
    public var action: () -> Void

    @State private var hovering = false

    public init(diameter: CGFloat = 20, helpText: String = "停止 (双击 Esc)", action: @escaping () -> Void) {
        self.diameter = diameter
        self.helpText = helpText
        self.action = action
    }

    public var body: some View {
        let palette = GlassPalette(colorScheme)
        let sq = max(6.5, diameter * 0.34)
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(palette.stopCircleFill)
                    .frame(width: diameter, height: diameter)
                RoundedRectangle(cornerRadius: max(1.6, sq * 0.24), style: .continuous)
                    .fill(palette.stopSquareFill)
                    .frame(width: sq, height: sq)
            }
            .scaleEffect(hovering ? 1.07 : 1.0)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
        }
        .help(helpText)
    }
}

/// Compact circular top-left '×' corner dismiss button.
public struct SkydiveCornerCloseButton: View {
    @Environment(\.colorScheme) private var colorScheme
    public var diameter: CGFloat
    public var helpText: String
    public var onHoverChanged: ((Bool) -> Void)?
    public var action: () -> Void

    @State private var hovering = false

    public init(
        diameter: CGFloat = 20,
        helpText: String = "隐藏",
        onHoverChanged: ((Bool) -> Void)? = nil,
        action: @escaping () -> Void
    ) {
        self.diameter = diameter
        self.helpText = helpText
        self.onHoverChanged = onHoverChanged
        self.action = action
    }

    public var body: some View {
        let palette = GlassPalette(colorScheme)
        let fill = palette.isDark
            ? Color(white: 0.18, opacity: hovering ? 0.94 : 0.80)
            : Color(white: 0.95, opacity: hovering ? 0.98 : 0.90)
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: max(8, diameter * 0.42), weight: .bold))
                .foregroundStyle(hovering ? palette.primaryText : palette.iconMuted)
                .frame(width: diameter, height: diameter)
                .background(
                    Circle()
                        .fill(fill)
                        .overlay(
                            Circle()
                                .strokeBorder(palette.controlBorder, lineWidth: 0.75)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 3, y: 1)
                )
                .scaleEffect(hovering ? 1.08 : 1.0)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
            onHoverChanged?(h)
        }
        .help(helpText)
    }
}

/// Configures window sharing type so macOS user screenshots (Cmd+Shift+4/5) capture our overlay
/// by default while `ScreenCaptureManager` excludes our own PID internally via `SCContentFilter`.
/// Set `SKYDIVE_OVERLAY_CAPTURABLE=0` to hide our windows from all screen capture.
@MainActor
public func applyOverlaySharingType(to window: NSWindow, config: EnvConfig = .shared) {
    window.sharingType = config.overlayCapturable ? .readOnly : .none
}

/// Converts CoreGraphics global top-left screen coordinates to AppKit bottom-left coordinates on the active display.
@MainActor
public func cgPointToAppKit(_ pt: CGPoint) -> NSPoint {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
    return NSPoint(x: pt.x, y: primaryHeight - pt.y)
}

