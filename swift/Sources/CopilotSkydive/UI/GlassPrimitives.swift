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

/// Native AppKit `CAShapeLayer` contour mask configuration applied directly to `LiquidGlassBackground`'s
/// backing `NSView.layer?.mask` during elastic shoulder flex, because SwiftUI `.clipShape` does not clip
/// AppKit `NSGlassEffectView`'s WindowServer backdrop layer.
public struct LiquidGlassFlexMask: Equatable, Sendable {
    public let capsuleSize: CGSize
    public let cornerRadius: CGFloat
    public let flex: BlossomFlexState
    public let backingSize: CGSize

    public init(
        capsuleSize: CGSize,
        cornerRadius: CGFloat,
        flex: BlossomFlexState,
        backingSize: CGSize
    ) {
        self.capsuleSize = capsuleSize
        self.cornerRadius = cornerRadius
        self.flex = flex
        self.backingSize = backingSize
    }

    public func makeCGPath(in bounds: CGRect, isFlipped: Bool) -> CGPath {
        let targetSize = CGSize(
            width: max(1, capsuleSize.width),
            height: max(1, capsuleSize.height)
        )
        let rect = bounds.isEmpty ? CGRect(origin: .zero, size: backingSize) : bounds
        if flex.isZero {
            let centered = CGRect(
                x: rect.midX - targetSize.width * 0.5,
                y: rect.midY - targetSize.height * 0.5,
                width: targetSize.width,
                height: targetSize.height
            )
            let r = min(cornerRadius, min(targetSize.width, targetSize.height) * 0.5)
            return CGPath(roundedRect: centered, cornerWidth: r, cornerHeight: r, transform: nil)
        }

        let points = BlossomContour.flexedRoundedRectPoints(
            size: targetSize,
            cornerRadius: cornerRadius,
            flex: flex
        )
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        let ySign: CGFloat = isFlipped ? -1.0 : 1.0
        path.move(to: CGPoint(x: rect.midX + CGFloat(first.x), y: rect.midY + ySign * CGFloat(first.y)))
        for pt in points.dropFirst() {
            path.addLine(to: CGPoint(x: rect.midX + CGFloat(pt.x), y: rect.midY + ySign * CGFloat(pt.y)))
        }
        path.closeSubpath()
        return path
    }
}

/// Native macOS 26/27 Liquid Glass surface (`NSGlassEffectView`) adapting automatically
/// to the system Light/Dark appearance, with graceful `NSVisualEffectView` fallback on macOS 15.
public struct LiquidGlassBackground: NSViewRepresentable {
    public static var usesNativeLiquidGlass: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    public var cornerRadius: CGFloat
    public var tintColor: NSColor?
    public var clearStyle: Bool
    public var interactive: Bool
    public var isHidden: Bool
    public var flexMask: LiquidGlassFlexMask?
    public var accessibilityIdentifier: String?

    public init(
        cornerRadius: CGFloat = 24,
        tintColor: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true,
        isHidden: Bool = false,
        flexMask: LiquidGlassFlexMask? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.tintColor = tintColor
        self.clearStyle = clearStyle
        self.interactive = interactive
        self.isHidden = isHidden
        self.flexMask = flexMask
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public func makeNSView(context: Context) -> NSView {
        let view: NSView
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
            view = glass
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
            view = v
        }
        applyVisibilityAndMask(to: view)
        return view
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
        applyVisibilityAndMask(to: nsView)
    }

    internal func applyVisibilityAndMask(to nsView: NSView) {
        if let accessibilityIdentifier, nsView.accessibilityIdentifier() != accessibilityIdentifier {
            nsView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        if nsView.isHidden != isHidden {
            nsView.isHidden = isHidden
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let flexMask, !flexMask.flex.isZero {
            let shapeLayer = (nsView.layer?.mask as? CAShapeLayer) ?? CAShapeLayer()
            let referenceRect = nsView.bounds.isEmpty
                ? CGRect(origin: .zero, size: flexMask.backingSize)
                : nsView.bounds
            shapeLayer.frame = referenceRect
            shapeLayer.path = flexMask.makeCGPath(in: referenceRect, isFlipped: nsView.isFlipped)
            if nsView.layer?.mask !== shapeLayer {
                nsView.layer?.mask = shapeLayer
            }
        } else if nsView.layer?.mask != nil {
            nsView.layer?.mask = nil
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

    /// Top/bottom optical veil opacities tuned separately for macOS 26+ native `NSGlassEffectView`
    /// (which already renders system Liquid Glass frosting) vs macOS 15 `NSVisualEffectView` fallback.
    public static func resolvedVeilOpacities(
        isDark: Bool,
        usesNativeLiquidGlass: Bool = LiquidGlassBackground.usesNativeLiquidGlass
    ) -> (top: Double, bottom: Double) {
        if usesNativeLiquidGlass {
            return isDark ? (0.18, 0.24) : (0.22, 0.14)
        }
        return isDark ? (0.28, 0.34) : (0.58, 0.46)
    }

    public static func resolvedVeilColors(
        isDark: Bool,
        usesNativeLiquidGlass: Bool = LiquidGlassBackground.usesNativeLiquidGlass
    ) -> [Color] {
        let opacities = resolvedVeilOpacities(
            isDark: isDark,
            usesNativeLiquidGlass: usesNativeLiquidGlass
        )
        if isDark {
            return [
                Color(red: 0.10, green: 0.12, blue: 0.16).opacity(opacities.top),
                Color(red: 0.07, green: 0.09, blue: 0.13).opacity(opacities.bottom)
            ]
        }
        return [
            Color.white.opacity(opacities.top),
            Color(red: 0.96, green: 0.97, blue: 0.99).opacity(opacities.bottom)
        ]
    }

    @ViewBuilder
    public func body(content: Content) -> some View {
        let palette = GlassPalette(colorScheme)
        let veilColors = Self.resolvedVeilColors(isDark: palette.isDark)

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

/// Crisp tactile press bounce button style used across Composer capsules, circular action buttons,
/// and status pill controls. Degrades cleanly to subtle opacity feedback under Reduce Motion.
public struct ComposerPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public var pressedScale: CGFloat

    public init(pressedScale: CGFloat = 0.92) {
        self.pressedScale = pressedScale
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? pressedScale : 1.0))
            .opacity(configuration.isPressed ? (reduceMotion ? 0.78 : 0.92) : 1.0)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.10)
                    : .spring(response: 0.18, dampingFraction: 0.68),
                value: configuration.isPressed
            )
    }
}

/// Hover tooltip mapping for the 6-petal Blossom surface across Listening, Muted, and Working states.
public struct BlossomHoverPresentation: Equatable, Sendable {
    public let systemName: String
    public let helpText: String

    public static func resolve(
        isWorking: Bool,
        isMuted: Bool = false,
        hotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    ) -> BlossomHoverPresentation {
        if isWorking {
            return BlossomHoverPresentation(
                systemName: "stop.fill",
                helpText: "点击中断当前任务 (双击 Esc)"
            )
        }
        if isMuted {
            return BlossomHoverPresentation(
                systemName: "stop.fill",
                helpText: "语音已静音 · 点击停止语音 (\(hotkeyLabel))"
            )
        }
        return BlossomHoverPresentation(
            systemName: "stop.fill",
            helpText: "点击停止语音 (\(hotkeyLabel))"
        )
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            .scaleEffect(!reduceMotion && hovering ? 1.07 : 1.0)
            .contentShape(Circle())
        }
        .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.90))
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
        }
        .help(helpText)
    }
}

/// Compact circular top-left '×' corner dismiss button.
public struct SkydiveCornerCloseButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                .scaleEffect(!reduceMotion && hovering ? 1.08 : 1.0)
                .contentShape(Circle())
        }
        .buttonStyle(ComposerPressButtonStyle(pressedScale: 0.88))
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
            onHoverChanged?(h)
        }
        .help(helpText)
    }
}

/// Returns `true` when executing inside an `XCTest` host process (`swift test`).
public var isRunningUnderXCTest: Bool {
    NSClassFromString("XCTestCase") != nil
}

/// Non-intrusive window level placed below the macOS desktop wallpaper so `XCTest` runs render
/// zero pixels onto the user's live desktop while preserving real `NSPanel` visibility, geometry,
/// `alphaValue`, and `hitTest` contracts.
public var xctestHiddenOverlayWindowLevel: NSWindow.Level {
    NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
}

/// Resolves the AppKit window level for an overlay panel.
/// Under `XCTest`, floating/statusBar/screenSaver overlays drop below the macOS desktop wallpaper
/// so background `swift test` runs render zero pixels on top of the user's live desktop or apps.
public func resolveOverlayWindowLevel(
    _ productionLevel: NSWindow.Level,
    underXCTest: Bool = isRunningUnderXCTest
) -> NSWindow.Level {
    underXCTest ? xctestHiddenOverlayWindowLevel : productionLevel
}

/// Orders an overlay panel visible while keeping `XCTest` runs non-intrusive:
/// - Production: calls `orderFrontRegardless()`.
/// - XCTest: enforces `xctestHiddenOverlayWindowLevel`, excludes from Windows menu, and calls
///   `orderBack(nil)` so `isVisible` and layout/hit-test assertions remain intact with zero pixels
///   rendered over the user's desktop or apps.
@MainActor
public func orderOverlayPanelFront(
    _ panel: NSWindow,
    underXCTest: Bool = isRunningUnderXCTest
) {
    if underXCTest {
        let hiddenLevel = xctestHiddenOverlayWindowLevel
        if panel.level != hiddenLevel {
            panel.level = hiddenLevel
        }
        panel.isExcludedFromWindowsMenu = true
        panel.orderBack(nil)
    } else {
        panel.orderFrontRegardless()
    }
}

/// Orders a key-capable panel visible for inline keyboard composition while keeping `XCTest`
/// runs strictly non-activating and hidden behind desktop wallpaper:
/// - Production: activates the app when `activateApp == true` and calls `makeKeyAndOrderFront(nil)`.
/// - XCTest: never calls `NSApp.activate(ignoringOtherApps: true)`, enforces
///   `xctestHiddenOverlayWindowLevel`, excludes from Windows menu, and calls `orderBack(nil)`.
@MainActor
public func orderOverlayPanelKeyOrBack(
    _ panel: NSWindow,
    activateApp: Bool = false,
    underXCTest: Bool = isRunningUnderXCTest
) {
    if underXCTest {
        let hiddenLevel = xctestHiddenOverlayWindowLevel
        if panel.level != hiddenLevel {
            panel.level = hiddenLevel
        }
        panel.isExcludedFromWindowsMenu = true
        panel.orderBack(nil)
    } else {
        if activateApp {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }
}

/// Configures window sharing type so macOS user screenshots (Cmd+Shift+4/5) capture our overlay
/// by default while `ScreenCaptureManager` excludes our own PID internally via `SCContentFilter`.
/// Set `SKYDIVE_OVERLAY_CAPTURABLE=0` to hide our windows from all screen capture.
@MainActor
public func applyOverlaySharingType(to window: NSWindow, config: EnvConfig = .shared) {
    window.sharingType = config.overlayCapturable ? .readOnly : .none
    if isRunningUnderXCTest {
        window.isExcludedFromWindowsMenu = true
    }
}

/// Converts CoreGraphics global top-left screen coordinates to AppKit bottom-left coordinates on the active display.
@MainActor
public func cgPointToAppKit(_ pt: CGPoint) -> NSPoint {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
    return NSPoint(x: pt.x, y: primaryHeight - pt.y)
}

