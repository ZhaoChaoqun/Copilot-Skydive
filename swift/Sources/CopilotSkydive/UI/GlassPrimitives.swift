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

    public var controlPressedFill: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.15)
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

    public var chipFill: Color {
        isDark ? Color.white.opacity(0.09) : Color.white.opacity(0.36)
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

    public func body(content: Content) -> some View {
        let palette = GlassPalette(colorScheme)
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
                        lineWidth: 1.0
                    )
            )
            .shadow(color: palette.contactShadowColor, radius: 4, x: 0, y: 1.5)
            .shadow(color: palette.ambientShadowColor, radius: 20, x: 0, y: 10)
    }
}

public extension View {
    func liquidGlassPlatter(
        cornerRadius: CGFloat = 24,
        tint: NSColor? = nil,
        clearStyle: Bool = false,
        interactive: Bool = true
    ) -> some View {
        modifier(LiquidGlassPlatterModifier(
            cornerRadius: cornerRadius,
            tint: tint,
            clearStyle: clearStyle,
            interactive: interactive
        ))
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

@MainActor
public func cgRectToAppKit(_ rect: CGRect) -> NSRect {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
    return NSRect(x: rect.origin.x, y: primaryHeight - rect.origin.y - rect.size.height, width: rect.size.width, height: rect.size.height)
}
