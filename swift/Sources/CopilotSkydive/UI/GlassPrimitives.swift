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
            v.layer?.masksToBounds = true
            return v
        }
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *), let glass = nsView as? NSGlassEffectView {
            glass.appearance = nil
            glass.cornerRadius = cornerRadius
            glass.tintColor = tintColor
            glass.style = clearStyle ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = interactive
            }
        } else if let v = nsView as? NSVisualEffectView {
            v.appearance = nil
            v.layer?.cornerRadius = cornerRadius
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
        focusRing: Bool = false
    ) -> some View {
        modifier(SkydiveLiquidGlassModifier(
            cornerRadius: cornerRadius,
            tint: tint,
            clearStyle: clearStyle,
            interactive: interactive,
            focusRing: focusRing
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

        content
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
            .shadow(color: palette.contactShadowColor, radius: 3.5, x: 0, y: 1.5)
            .shadow(color: palette.ambientShadowColor, radius: 16, x: 0, y: 7)
    }
}

// MARK: - Original ChatGPT Skydive 6-Lobe Translucent Cloud Orb & Micro-Controls

/// Smooth 6-petal scalloped cloud contour matching original ChatGPT Skydive's floating orb.
public struct ScallopedCloudShape: Shape {
    public var lobes: Int
    public var amplitude: CGFloat
    public var phaseAngle: CGFloat

    public init(lobes: Int = 6, amplitude: CGFloat = 0.09, phaseAngle: CGFloat = -.pi / 2) {
        self.lobes = lobes
        self.amplitude = amplitude
        self.phaseAngle = phaseAngle
    }

    public func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let baseR = min(rect.width, rect.height) * 0.44
        let steps = 144
        var path = Path()
        for i in 0...steps {
            let theta = (CGFloat(i) / CGFloat(steps)) * (.pi * 2.0)
            let wave = cos(CGFloat(lobes) * (theta - phaseAngle))
            let r = baseR * (1.0 + amplitude * (0.55 * wave + 0.45 * abs(wave) * (wave >= 0 ? 1 : -0.65)))
            let pt = CGPoint(x: cx + r * cos(theta), y: cy + r * sin(theta))
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        path.closeSubpath()
        return path
    }
}

/// Soft rounded triangular pointer-drop emblem centered inside the 6-lobe cloud orb.
private struct RoundedPointerDropShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let p0 = CGPoint(x: w * 0.16, y: h * 0.12)
        let p1 = CGPoint(x: w * 0.90, y: h * 0.45)
        let p2 = CGPoint(x: w * 0.40, y: h * 0.92)

        var path = Path()
        path.move(to: CGPoint(x: (p0.x + p2.x) * 0.5, y: (p0.y + p2.y) * 0.5))
        path.addQuadCurve(to: CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5), control: p0)
        path.addQuadCurve(to: CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5), control: p1)
        path.addQuadCurve(to: CGPoint(x: (p0.x + p2.x) * 0.5, y: (p0.y + p2.y) * 0.5), control: p2)
        path.closeSubpath()
        return path
    }
}

/// Authentic ChatGPT Skydive 6-lobe liquid glass cloud orb:
/// - Listening: dreamy frosted soft ice-blue / periwinkle translucent cloud breathing with audioLevel
/// - Working: luminous vibrant electric sky-blue / azure glowing cloud with fluid sway
/// - MiniMode: compact 30pt translucent cloud badge hanging below the focused `Talk or type` capsule
public struct SkydiveCloudOrbView: View {
    public var isWorking: Bool
    public var isMuted: Bool
    public var isSpeaking: Bool
    public var audioLevel: Float
    public var size: CGFloat
    public var miniMode: Bool

    public init(
        isWorking: Bool,
        isMuted: Bool = false,
        isSpeaking: Bool = false,
        audioLevel: Float = 0,
        size: CGFloat = 68,
        miniMode: Bool = false
    ) {
        self.isWorking = isWorking
        self.isMuted = isMuted
        self.isSpeaking = isSpeaking
        self.audioLevel = audioLevel
        self.size = size
        self.miniMode = miniMode
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let rms = isMuted ? 0.0 : Double(min(max(audioLevel, 0), 1.0))
            let breath = isWorking
                ? (1.0 + 0.032 * sin(t * 3.8))
                : (1.0 + 0.018 * sin(t * 2.1) + rms * 0.085)
            let rotDeg = isWorking ? sin(t * 1.4) * 6.0 : sin(t * 0.7) * 2.5

            ZStack {
                if miniMode {
                    ScallopedCloudShape(lobes: 6, amplitude: 0.09)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.90, green: 0.92, blue: 0.96).opacity(0.92),
                                    Color(red: 0.80, green: 0.84, blue: 0.90).opacity(0.88)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            ScallopedCloudShape(lobes: 6, amplitude: 0.09)
                                .stroke(Color.white.opacity(0.82), lineWidth: 1.0)
                        )
                        .shadow(color: Color.black.opacity(0.16), radius: 5, y: 2)
                } else {
                    ScallopedCloudShape(lobes: 6, amplitude: 0.095)
                        .fill(
                            isWorking
                                ? Color(red: 0.16, green: 0.62, blue: 1.00).opacity(0.42)
                                : (isMuted
                                    ? Color(red: 0.86, green: 0.60, blue: 0.24).opacity(0.18)
                                    : Color(red: 0.45, green: 0.66, blue: 0.95).opacity(isSpeaking ? 0.34 : 0.20))
                        )
                        .blur(radius: isWorking ? 10 : 7)
                        .scaleEffect(isWorking ? 1.06 : (1.0 + rms * 0.08))

                    ScallopedCloudShape(lobes: 6, amplitude: 0.09)
                        .fill(
                            RadialGradient(
                                colors: isWorking
                                    ? [
                                        Color(red: 0.56, green: 0.88, blue: 1.00).opacity(0.96),
                                        Color(red: 0.26, green: 0.67, blue: 1.00).opacity(0.92),
                                        Color(red: 0.16, green: 0.50, blue: 0.98).opacity(0.88)
                                    ]
                                    : [
                                        Color(red: 0.86, green: 0.93, blue: 1.00).opacity(isMuted ? 0.78 : 0.90),
                                        Color(red: 0.66, green: 0.80, blue: 0.96).opacity(isMuted ? 0.72 : 0.84),
                                        Color(red: 0.56, green: 0.72, blue: 0.92).opacity(isMuted ? 0.66 : 0.76)
                                    ],
                                center: UnitPoint(x: 0.38, y: 0.30),
                                startRadius: size * 0.04,
                                endRadius: size * 0.54
                            )
                        )
                        .overlay(
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: isWorking
                                            ? [Color(red: 0.36, green: 0.82, blue: 1.00).opacity(0.75), Color.clear]
                                            : [Color.white.opacity(0.55), Color.clear],
                                        center: UnitPoint(x: 0.35, y: 0.28),
                                        startRadius: 2,
                                        endRadius: size * 0.36
                                    )
                                )
                                .clipShape(ScallopedCloudShape(lobes: 6, amplitude: 0.09))
                        )
                        .overlay(
                            ScallopedCloudShape(lobes: 6, amplitude: 0.09)
                                .stroke(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(isWorking ? 0.88 : 0.92),
                                            Color.white.opacity(0.30),
                                            (isWorking
                                                ? Color(red: 0.10, green: 0.42, blue: 0.92)
                                                : Color(red: 0.38, green: 0.52, blue: 0.74)
                                            ).opacity(0.36)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 1.3
                                )
                        )
                        .rotationEffect(.degrees(rotDeg))
                        .shadow(
                            color: isWorking
                                ? Color(red: 0.14, green: 0.54, blue: 1.00).opacity(0.38)
                                : Color.black.opacity(0.16),
                            radius: isWorking ? 12 : 8,
                            y: 4
                        )

                    RoundedPointerDropShape()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.09, green: 0.13, blue: 0.22).opacity(0.92),
                                    Color(red: 0.13, green: 0.20, blue: 0.34).opacity(0.86)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: size * 0.33, height: size * 0.33)
                        .offset(x: size * 0.01, y: size * 0.01)
                        .shadow(color: Color.white.opacity(0.28), radius: 2, y: 1)
                }
            }
            .frame(width: size, height: size)
            .scaleEffect(breath)
        }
    }
}

/// 4-dot vertical reactive audio level meter shown inside the focused `Talk or type` capsule.
public struct SkydiveAudioDotsView: View {
    @Environment(\.colorScheme) private var colorScheme
    public var audioLevel: Float
    public var active: Bool

    public init(audioLevel: Float, active: Bool = true) {
        self.audioLevel = audioLevel
        self.active = active
    }

    private let phases: [Double] = [0.0, 1.1, 2.2, 3.3]

    public var body: some View {
        let palette = GlassPalette(colorScheme)
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let rms = Double(min(max(audioLevel, 0), 1.0))
            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { idx in
                    let wave = active ? (0.45 + 0.55 * sin(t * 7.2 + phases[idx])) : 0.2
                    let h = 3.2 + (active ? (rms * 10.0 * wave + (rms > 0.03 ? 1.5 * wave : 0)) : 0)
                    Capsule()
                        .fill(palette.iconPrimary.opacity(active ? 0.82 : 0.35))
                        .frame(width: 3.0, height: min(14.0, max(3.0, h)))
                }
            }
            .frame(height: 16)
        }
    }
}

/// Solid high-contrast circular Stop button with rounded inner square (black/white in Light, white/black in Dark).
public struct SkydiveStopCircleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    public var diameter: CGFloat
    public var helpText: String
    public var action: () -> Void

    @State private var hovering = false

    public init(diameter: CGFloat = 20, helpText: String = "停止 (Esc)", action: @escaping () -> Void) {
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
public func applyOverlaySharingType(to window: NSWindow) {
    window.sharingType = EnvConfig.shared.overlayCapturable ? .readOnly : .none
}

/// Converts CoreGraphics global top-left screen coordinates to AppKit bottom-left coordinates on the active display.
@MainActor
public func cgPointToAppKit(_ pt: CGPoint) -> NSPoint {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
    return NSPoint(x: pt.x, y: primaryHeight - pt.y)
}

