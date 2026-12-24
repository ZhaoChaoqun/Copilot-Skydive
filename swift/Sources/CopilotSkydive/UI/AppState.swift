import AppKit
import CoreGraphics
import Foundation
import SwiftUI

public enum AppLifecycle {
    /// Regular activation policy so Copilot Skydive appears in the macOS Dock (matching native ChatGPT Skydive),
    /// while non-activating floating panels + `ExternalAppTracker` keep focus on the user's active external app.
    public static let activationPolicy: NSApplication.ActivationPolicy = .regular

    @MainActor
    public static func handleDockReopen(state: AppState, composerPanel: ComposerPanelController) {
        if !composerPanel.isPanelVisible {
            composerPanel.show()
        } else if !state.isExpanded {
            state.isExpanded = true
            composerPanel.show()
        } else {
            composerPanel.show()
        }
    }
}

public enum AgentPhase: String, Sendable {
    case idle
    case listening
    case composing
    case thinking
    case working
    case responding
    case muted
}

public struct ScreenHighlight: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Global top-left screen coordinates (CoreGraphics coordinate system).
    public var screenRect: CGRect
    public var caption: String
    public let createdAt: Date

    public init(id: UUID = UUID(), screenRect: CGRect, caption: String = "", createdAt: Date = Date()) {
        self.id = id
        self.screenRect = screenRect
        self.caption = caption
        self.createdAt = createdAt
    }
}

public struct ClickRipple: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var screenPoint: CGPoint
    public let createdAt: Date

    public init(id: UUID = UUID(), screenPoint: CGPoint, createdAt: Date = Date()) {
        self.id = id
        self.screenPoint = screenPoint
        self.createdAt = createdAt
    }
}

/// 11 native Apple typography styles matching original ChatGPT Skydive `label ... style <STYLE>`.
public enum LabelFontStyle: String, Codable, CaseIterable, Sendable {
    case largetitle
    case title1
    case title2
    case title3
    case headline
    case body
    case callout
    case subheadline
    case footnote
    case caption1
    case caption2

    public var defaultPointSize: CGFloat {
        switch self {
        case .largetitle: return 34.0
        case .title1: return 28.0
        case .title2: return 22.0
        case .title3: return 20.0
        case .headline: return 17.0
        case .body: return 17.0
        case .callout: return 16.0
        case .subheadline: return 15.0
        case .footnote: return 13.0
        case .caption1: return 12.0
        case .caption2: return 11.0
        }
    }

    public func fontWeight(emphasized: Bool) -> Font.Weight {
        if emphasized { return .bold }
        switch self {
        case .largetitle, .title1, .title2, .title3, .headline:
            return .semibold
        case .body, .callout, .subheadline, .footnote, .caption1, .caption2:
            return .medium
        }
    }

    public static func parse(_ raw: String?) -> LabelFontStyle? {
        guard let raw else { return nil }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        switch normalized {
        case "largetitle": return .largetitle
        case "title1", "title": return .title1
        case "title2": return .title2
        case "title3": return .title3
        case "headline": return .headline
        case "body": return .body
        case "callout": return .callout
        case "subheadline", "subhead": return .subheadline
        case "footnote": return .footnote
        case "caption1", "caption": return .caption1
        case "caption2": return .caption2
        default: return nil
        }
    }
}

/// Backing appearance for floating labels and `ink text1` replies:
/// - `.off`: borderless crisp typography with subtle dual contrast shadow (default for `label`, matching original ChatGPT Skydive)
/// - `.glass`: translucent Liquid Glass capsule
/// - `.dark`: sleek fit-content high-contrast pill (default for `ink text1`, tintable via `ink bg on [COLOR]`)
public enum LabelBackingStyle: String, Codable, Equatable, CaseIterable, Sendable {
    case off
    case glass
    case dark

    public static func parse(_ raw: String?) -> LabelBackingStyle? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none", "clear", "transparent", "plain":
            return .off
        case "glass", "frosted", "liquid", "light":
            return .glass
        case "dark", "pill", "solid", "black":
            return .dark
        default:
            return nil
        }
    }
}

/// Parses inline `[[sf:<symbol-name>]]` tokens into text & validated SF Symbol segments.
/// Unknown SF Symbol names safely fall back to rendering the original literal token.
public enum SFSymbolRichText {
    public enum Segment: Equatable, Sendable {
        case text(String)
        case symbol(String)
    }

    public static func parse(
        _ raw: String,
        symbolValidator: (String) -> Bool = { name in
            NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        }
    ) -> [Segment] {
        guard !raw.isEmpty else { return [] }
        var segments: [Segment] = []
        var cursor = raw.startIndex
        let openTag = "[[sf:"
        let closeTag = "]]"

        func appendText(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            if case .text(let prev) = segments.last {
                segments[segments.count - 1] = .text(prev + chunk)
            } else {
                segments.append(.text(chunk))
            }
        }

        while cursor < raw.endIndex {
            guard let startRange = raw.range(of: openTag, range: cursor..<raw.endIndex) else {
                appendText(String(raw[cursor...]))
                break
            }
            if startRange.lowerBound > cursor {
                appendText(String(raw[cursor..<startRange.lowerBound]))
            }
            guard let endRange = raw.range(of: closeTag, range: startRange.upperBound..<raw.endIndex) else {
                appendText(String(raw[startRange.lowerBound...]))
                break
            }
            let symbolName = String(raw[startRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !symbolName.isEmpty && symbolValidator(symbolName) {
                segments.append(.symbol(symbolName))
            } else {
                appendText(String(raw[startRange.lowerBound..<endRange.upperBound]))
            }
            cursor = endRange.upperBound
        }
        return segments
    }

    public static func renderText(
        _ raw: String,
        symbolValidator: (String) -> Bool = { name in
            NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        }
    ) -> Text {
        let segments = parse(raw, symbolValidator: symbolValidator)
        guard !segments.isEmpty else { return Text("") }
        return segments.reduce(Text("")) { acc, seg in
            switch seg {
            case .text(let str):
                return acc + Text(str)
            case .symbol(let name):
                return acc + Text(Image(systemName: name))
            }
        }
    }
}

/// Static pixel-anchored floating label faithful to original ChatGPT Skydive (`label X,Y ... : TEXT`),
/// supporting 11 Apple typography styles, inline `[[sf:...]]` SF Symbols, optional `bg=off|glass|dark`,
/// standalone canvas targeting, and window-attachment visibility.
public struct FloatingLabel: Identifiable, Equatable, Codable, Sendable {
    public static let defaultFontSize: CGFloat = 20.0
    public static let minFontSize: CGFloat = 11.0
    public static let maxFontSize: CGFloat = 120.0

    public let id: String
    public var text: String
    /// Normalized `[0, 1]` screen coordinates (top-left origin).
    public var x: Double
    public var y: Double
    public var color: String?
    public var fontSize: CGFloat
    public var fontStyle: LabelFontStyle?
    public var fontName: String?
    public var emphasized: Bool
    public var backing: LabelBackingStyle
    /// Optional pill fill color token (e.g. `"black"`, `"white"`, `"blue"`, `"#1e293b"`) used when `backing == .dark`.
    public var backgroundColor: String?
    /// When `true`, `(x, y)` is treated as the label's top-left corner (`label X,Y ... : TEXT` / `ink text1`),
    /// otherwise centered around `(x, y)`.
    public var anchorTopLeft: Bool
    /// Optional standalone floating canvas window ID (`nil` = main desktop overlay).
    public var canvasID: String?
    /// PID of the frontmost external app at creation time (`nil` = always visible).
    public var attachedAppPID: pid_t?
    /// Optional CoreGraphics display ID (`nil` = untagged / primary display).
    public var displayID: CGDirectDisplayID?

    public init(
        id: String,
        text: String,
        x: Double,
        y: Double,
        color: String? = nil,
        fontSize: CGFloat = FloatingLabel.defaultFontSize,
        fontStyle: LabelFontStyle? = nil,
        fontName: String? = nil,
        emphasized: Bool = false,
        backing: LabelBackingStyle = .off,
        backgroundColor: String? = nil,
        anchorTopLeft: Bool = false,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.id = id
        self.text = text
        self.x = min(0.98, max(0.02, x))
        self.y = min(0.96, max(0.02, y))
        self.color = color
        self.fontStyle = fontStyle
        let trimmedFont = fontName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fontName = (trimmedFont?.isEmpty == false) ? trimmedFont : nil
        let effectiveSize = fontSize > 0 ? fontSize : (fontStyle?.defaultPointSize ?? Self.defaultFontSize)
        self.fontSize = CGFloat(min(Double(Self.maxFontSize), max(Double(Self.minFontSize), Double(effectiveSize))))
        self.emphasized = emphasized
        self.backing = backing
        let trimmedBG = backgroundColor?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.backgroundColor = (trimmedBG?.isEmpty == false) ? trimmedBG : nil
        self.anchorTopLeft = anchorTopLeft
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.canvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        self.attachedAppPID = (attachedAppPID ?? 0) > 0 ? attachedAppPID : nil
        self.displayID = (displayID ?? 0) != 0 ? displayID : nil
    }
}

/// Interactive draggable Liquid Glass backing container (`platter x1 y1 x2 y2 [tint] [radius] [id] [canvas]`).
public struct GlassPlatter: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    /// Global CoreGraphics top-left screen rect (or local rect when `canvasID != nil`).
    public var screenRect: CGRect
    public var tint: DrawnShapeColor?
    public var cornerRadius: CGFloat
    public var canvasID: String?
    public var attachedAppPID: pid_t?
    /// Optional CoreGraphics display ID (`nil` = untagged / primary display).
    public var displayID: CGDirectDisplayID?

    public init(
        id: String,
        screenRect: CGRect,
        tint: DrawnShapeColor? = nil,
        cornerRadius: CGFloat = 22.0,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.id = id
        self.screenRect = CGRect(
            x: screenRect.origin.x,
            y: screenRect.origin.y,
            width: max(48.0, screenRect.width),
            height: max(36.0, screenRect.height)
        )
        self.tint = tint
        self.cornerRadius = CGFloat(min(48.0, max(6.0, Double(cornerRadius))))
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.canvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        self.attachedAppPID = (attachedAppPID ?? 0) > 0 ? attachedAppPID : nil
        self.displayID = (displayID ?? 0) != 0 ? displayID : nil
    }
}

/// Standalone translucent Liquid Glass floating whiteboard window (`canvas open [id] [title] [x y w h]`).
public struct FloatingCanvasWindow: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var title: String
    /// Global CoreGraphics top-left screen rect.
    public var screenRect: CGRect

    public init(
        id: String,
        title: String,
        screenRect: CGRect
    ) {
        self.id = id
        self.title = title.isEmpty ? "Canvas" : title
        self.screenRect = CGRect(
            x: screenRect.origin.x,
            y: screenRect.origin.y,
            width: max(200.0, screenRect.width),
            height: max(100.0, screenRect.height)
        )
    }
}

public enum DrawnShapeKind: String, Codable, CaseIterable, Sendable {
    case circle
    case rect
    case arrow
    case line
    case polyline
    case arc
    case pen

    public static func parse(_ raw: String) -> DrawnShapeKind? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "circle", "oval", "ellipse", "ring", "圆", "圆形":
            return .circle
        case "rect", "rectangle", "box", "fill", "square", "矩形", "方框", "正方形":
            return .rect
        case "arrow", "pointer", "箭头":
            return .arrow
        case "line", "segment", "直线", "线段":
            return .line
        case "polyline", "polygon", "path", "curve", "折线", "多边形", "曲线":
            return .polyline
        case "arc", "圆弧", "弧线":
            return .arc
        case "pen", "pen2", "pen3", "pen4", "pen5", "pen6", "pen7", "ink", "stroke", "freehand", "手绘", "画笔":
            return .pen
        default:
            return nil
        }
    }
}

public struct DrawnShapeColor: Equatable, Codable, Sendable {
    public let name: String
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public static let defaultCyan = DrawnShapeColor(name: "cyan", red: 0.22, green: 0.88, blue: 1.0, alpha: 1.0)

    public init(name: String, red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.name = name
        self.red = min(1.0, max(0.0, red))
        self.green = min(1.0, max(0.0, green))
        self.blue = min(1.0, max(0.0, blue))
        self.alpha = min(1.0, max(0.0, alpha))
    }

    public var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue, opacity: alpha)
    }

    public static func parse(_ raw: String?) -> DrawnShapeColor {
        guard let raw else { return .defaultCyan }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .defaultCyan }
        let lower = trimmed.lowercased()

        if lower.hasPrefix("#"), let hex = parseHex(lower) {
            return hex
        }

        switch lower {
        case "red", "crimson", "scarlet", "红", "红色":
            return DrawnShapeColor(name: "red", red: 1.0, green: 0.23, blue: 0.19)
        case "blue", "cobalt", "蓝", "蓝色":
            return DrawnShapeColor(name: "blue", red: 0.18, green: 0.56, blue: 1.0)
        case "cyan", "aqua", "teal", "青", "青色", "天蓝":
            return .defaultCyan
        case "green", "emerald", "lime", "绿", "绿色":
            return DrawnShapeColor(name: "green", red: 0.20, green: 0.86, blue: 0.45)
        case "yellow", "gold", "amber", "黄", "黄色":
            return DrawnShapeColor(name: "yellow", red: 1.0, green: 0.84, blue: 0.08)
        case "orange", "橙", "橙色", "橘", "橘色":
            return DrawnShapeColor(name: "orange", red: 1.0, green: 0.58, blue: 0.08)
        case "purple", "violet", "indigo", "紫", "紫色":
            return DrawnShapeColor(name: "purple", red: 0.69, green: 0.38, blue: 1.0)
        case "pink", "rose", "粉", "粉色", "粉红":
            return DrawnShapeColor(name: "pink", red: 1.0, green: 0.52, blue: 0.72)
        case "magenta", "fuchsia", "洋红", "品红":
            return DrawnShapeColor(name: "magenta", red: 0.90, green: 0.14, blue: 0.56)
        case "white", "白", "白色":
            return DrawnShapeColor(name: "white", red: 1.0, green: 1.0, blue: 1.0)
        case "black", "黑", "黑色":
            return DrawnShapeColor(name: "black", red: 0.08, green: 0.08, blue: 0.10)
        case "gray", "grey", "灰", "灰色":
            return DrawnShapeColor(name: "gray", red: 0.45, green: 0.47, blue: 0.52)
        case "clear", "transparent":
            return DrawnShapeColor(name: "clear", red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        default:
            return .defaultCyan
        }
    }

    private static func parseHex(_ lowerHex: String) -> DrawnShapeColor? {
        let digits = String(lowerHex.dropFirst())
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        switch digits.count {
        case 3:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 8) & 0xF) / 15.0
            let g = Double((v >> 4) & 0xF) / 15.0
            let b = Double(v & 0xF) / 15.0
            return DrawnShapeColor(name: lowerHex, red: r, green: g, blue: b, alpha: 1.0)
        case 6:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 16) & 0xFF) / 255.0
            let g = Double((v >> 8) & 0xFF) / 255.0
            let b = Double(v & 0xFF) / 255.0
            return DrawnShapeColor(name: lowerHex, red: r, green: g, blue: b, alpha: 1.0)
        case 8:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 24) & 0xFF) / 255.0
            let g = Double((v >> 16) & 0xFF) / 255.0
            let b = Double((v >> 8) & 0xFF) / 255.0
            let a = Double(v & 0xFF) / 255.0
            return DrawnShapeColor(name: lowerHex, red: r, green: g, blue: b, alpha: a)
        default:
            return nil
        }
    }

    /// Returns true if this color matches an expected color name (English/Chinese) or hex value.
    public func matches(expected rawExpected: String) -> Bool {
        let trimmed = rawExpected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        let target = DrawnShapeColor.parse(trimmed)
        if name.lowercased() == target.name.lowercased() || name.lowercased() == trimmed {
            return true
        }
        let dr = red - target.red
        let dg = green - target.green
        let db = blue - target.blue
        let dist = sqrt(dr * dr + dg * dg + db * db)
        return dist < 0.34
    }
}

public typealias ScreenShape = DrawnShape

public struct DrawnShape: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let kind: DrawnShapeKind
    public let color: DrawnShapeColor
    /// Optional independent fill color (when nil, fills use `color` with `fillOpacity`).
    public let fillColor: DrawnShapeColor?
    /// Whether the stroke outline is drawn (`false` for pure `fill` rectangles with no explicit stroke).
    public let hasStroke: Bool
    public let lineWidth: CGFloat
    public let fillOpacity: Double
    /// Global CoreGraphics top-left screen coordinates.
    public let center: CGPoint?
    public let radius: CGFloat?
    public let rect: CGRect?
    public let startPoint: CGPoint?
    public let endPoint: CGPoint?
    public let points: [CGPoint]?
    /// Start/end angles in degrees for `.arc` (0° = 3 o'clock, clockwise).
    public let startAngle: Double?
    public let endAngle: Double?
    public let closed: Bool
    public let smooth: Bool
    public let label: String
    public var group: String?
    public var shapeID: String?
    /// Optional standalone floating canvas window ID (`nil` = main desktop overlay).
    public var canvasID: String?
    /// PID of the frontmost external app at creation time (`nil` = always visible).
    public var attachedAppPID: pid_t?
    /// Optional CoreGraphics display ID (`nil` = untagged / primary display).
    public var displayID: CGDirectDisplayID?
    public let durationSeconds: Double?
    public let animationDelay: Double
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: DrawnShapeKind,
        color: DrawnShapeColor = .defaultCyan,
        fillColor: DrawnShapeColor? = nil,
        hasStroke: Bool = true,
        lineWidth: CGFloat = 4.0,
        fillOpacity: Double = 0.10,
        center: CGPoint? = nil,
        radius: CGFloat? = nil,
        rect: CGRect? = nil,
        startPoint: CGPoint? = nil,
        endPoint: CGPoint? = nil,
        points: [CGPoint]? = nil,
        startAngle: Double? = nil,
        endAngle: Double? = nil,
        closed: Bool = false,
        smooth: Bool = true,
        label: String = "",
        group: String? = nil,
        shapeID: String? = nil,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        durationSeconds: Double? = nil,
        animationDelay: Double = 0.0,
        createdAt: Date = Date(),
        displayID: CGDirectDisplayID? = nil
    ) {
        self.id = id
        self.kind = kind
        self.color = color
        self.fillColor = fillColor
        self.hasStroke = hasStroke
        self.lineWidth = lineWidth
        self.fillOpacity = fillOpacity
        self.center = center
        self.radius = radius
        self.rect = rect
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.points = points
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.closed = closed
        self.smooth = smooth
        self.label = label
        let trimmedGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = (trimmedGroup?.isEmpty == false) ? trimmedGroup : nil
        let trimmedShapeID = shapeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.shapeID = (trimmedShapeID?.isEmpty == false) ? trimmedShapeID : nil
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.canvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        self.attachedAppPID = (attachedAppPID ?? 0) > 0 ? attachedAppPID : nil
        self.displayID = (displayID ?? 0) != 0 ? displayID : nil
        self.durationSeconds = durationSeconds
        self.animationDelay = max(0.0, animationDelay)
        self.createdAt = createdAt
    }

    public func matchesIdentifier(_ identifier: String) -> Bool {
        let needle = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }
        if let group = group?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), group == needle {
            return true
        }
        if let shapeID = shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), shapeID == needle {
            return true
        }
        return id.uuidString.lowercased() == needle
    }

    public func withAnimationDelay(_ delay: Double) -> DrawnShape {
        withID(id, animationDelay: delay)
    }

    public func withAttachedAppPID(_ pid: pid_t?) -> DrawnShape {
        DrawnShape(
            id: id,
            kind: kind,
            color: color,
            fillColor: fillColor,
            hasStroke: hasStroke,
            lineWidth: lineWidth,
            fillOpacity: fillOpacity,
            center: center,
            radius: radius,
            rect: rect,
            startPoint: startPoint,
            endPoint: endPoint,
            points: points,
            startAngle: startAngle,
            endAngle: endAngle,
            closed: closed,
            smooth: smooth,
            label: label,
            group: group,
            shapeID: shapeID,
            canvasID: canvasID,
            attachedAppPID: pid,
            durationSeconds: durationSeconds,
            animationDelay: animationDelay,
            createdAt: createdAt,
            displayID: displayID
        )
    }

    public func withDisplayID(_ displayID: CGDirectDisplayID?) -> DrawnShape {
        DrawnShape(
            id: id,
            kind: kind,
            color: color,
            fillColor: fillColor,
            hasStroke: hasStroke,
            lineWidth: lineWidth,
            fillOpacity: fillOpacity,
            center: center,
            radius: radius,
            rect: rect,
            startPoint: startPoint,
            endPoint: endPoint,
            points: points,
            startAngle: startAngle,
            endAngle: endAngle,
            closed: closed,
            smooth: smooth,
            label: label,
            group: group,
            shapeID: shapeID,
            canvasID: canvasID,
            attachedAppPID: attachedAppPID,
            durationSeconds: durationSeconds,
            animationDelay: animationDelay,
            createdAt: createdAt,
            displayID: displayID
        )
    }

    public func withID(_ newID: UUID, animationDelay: Double? = nil) -> DrawnShape {
        DrawnShape(
            id: newID,
            kind: kind,
            color: color,
            fillColor: fillColor,
            hasStroke: hasStroke,
            lineWidth: lineWidth,
            fillOpacity: fillOpacity,
            center: center,
            radius: radius,
            rect: rect,
            startPoint: startPoint,
            endPoint: endPoint,
            points: points,
            startAngle: startAngle,
            endAngle: endAngle,
            closed: closed,
            smooth: smooth,
            label: label,
            group: group,
            shapeID: shapeID,
            canvasID: canvasID,
            attachedAppPID: attachedAppPID,
            durationSeconds: durationSeconds,
            animationDelay: animationDelay ?? self.animationDelay,
            createdAt: createdAt,
            displayID: displayID
        )
    }

    /// Bounding box in CoreGraphics global top-left screen coordinates.
    public var screenBounds: CGRect {
        switch kind {
        case .circle:
            if let c = center, let r = radius {
                return CGRect(x: c.x - r, y: c.y - r, width: r * 2.0, height: r * 2.0)
            }
            return rect ?? .zero
        case .arc:
            if let c = center, let r = radius {
                let sDeg = startAngle ?? 0.0
                let eDeg = endAngle ?? 180.0
                let samples = 24
                var minX = CGFloat.greatestFiniteMagnitude
                var maxX = -CGFloat.greatestFiniteMagnitude
                var minY = CGFloat.greatestFiniteMagnitude
                var maxY = -CGFloat.greatestFiniteMagnitude
                let span = eDeg - sDeg
                for i in 0...samples {
                    let deg = sDeg + span * (Double(i) / Double(samples))
                    let rad = deg * .pi / 180.0
                    let px = c.x + r * CGFloat(cos(rad))
                    let py = c.y + r * CGFloat(sin(rad))
                    minX = min(minX, px)
                    maxX = max(maxX, px)
                    minY = min(minY, py)
                    maxY = max(maxY, py)
                }
                if minX.isFinite && maxX.isFinite {
                    return CGRect(
                        x: minX,
                        y: minY,
                        width: max(4.0, maxX - minX),
                        height: max(4.0, maxY - minY)
                    )
                }
                return CGRect(x: c.x - r, y: c.y - r, width: r * 2.0, height: r * 2.0)
            }
            return rect ?? .zero
        case .rect:
            return rect ?? .zero
        case .line, .arrow:
            if let s = startPoint, let e = endPoint {
                return CGRect(
                    x: min(s.x, e.x),
                    y: min(s.y, e.y),
                    width: max(2.0, abs(e.x - s.x)),
                    height: max(2.0, abs(e.y - s.y))
                )
            }
            return rect ?? .zero
        case .polyline, .pen:
            if let pts = points, let first = pts.first {
                var minX = first.x
                var maxX = first.x
                var minY = first.y
                var maxY = first.y
                for pt in pts.dropFirst() {
                    minX = min(minX, pt.x)
                    maxX = max(maxX, pt.x)
                    minY = min(minY, pt.y)
                    maxY = max(maxY, pt.y)
                }
                return CGRect(
                    x: minX,
                    y: minY,
                    width: max(2.0, maxX - minX),
                    height: max(2.0, maxY - minY)
                )
            }
            return rect ?? .zero
        }
    }
}

/// Pure scheduler assigning sequential stroke stagger delays to shapes emitted within a single batch.
public struct ShapeStaggerScheduler: Sendable {
    public static let staggerInterval: Double = 0.125
    public static let maxBatchDelay: Double = 2.4

    private var nextAvailableStart: Double = 0

    public init() {}

    public mutating func nextDelay(now: Double) -> Double {
        let scheduledStart = max(now, nextAvailableStart)
        let delay = min(Self.maxBatchDelay, max(0.0, scheduledStart - now))
        nextAvailableStart = now + delay + Self.staggerInterval
        return delay
    }

    public mutating func reset() {
        nextAvailableStart = 0
    }
}

/// Pure style resolver for the floating answer pill (`say` style flags and `style_answer` command).
public enum AnswerStyleResolver {
    public static let defaultFontSize: CGFloat = 15.0
    public static let minFontSize: CGFloat = 12.0
    public static let maxFontSize: CGFloat = 120.0

    public enum BackingTone: Equatable, Sendable {
        case adaptive
        case darkHighContrast
        case lightHighContrast
    }

    public static func clampFontSize(_ size: Double) -> CGFloat {
        CGFloat(min(Double(maxFontSize), max(Double(minFontSize), size)))
    }

    public static func parseFontSize(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        switch lower {
        case "small", "sm", "小", "小号":
            return 13.0
        case "normal", "default", "regular", "标准", "默认", "正常":
            return 15.0
        case "medium", "md", "中", "中号":
            return 20.0
        case "large", "lg", "big", "大", "大号":
            return 28.0
        case "xlarge", "xl", "huge", "extra_large", "超大", "特大":
            return 42.0
        default:
            var numeric = lower
            if numeric.hasSuffix("pt") || numeric.hasSuffix("px") {
                numeric = String(numeric.dropLast(2)).trimmingCharacters(in: .whitespaces)
            }
            guard let val = Double(numeric), val.isFinite, val > 0 else { return nil }
            return clampFontSize(val)
        }
    }

    public static func scaledFontSize(current: CGFloat, factor: Double) -> CGFloat {
        let clampedFactor = min(4.0, max(0.25, factor))
        return clampFontSize(Double(current) * clampedFactor)
    }

    /// Returns canonical color token (`"red"`, `"amber"`, `"#ff3b30"`, etc.), or `nil` for default/reset.
    public static func normalizeColor(_ raw: String?) -> (recognized: Bool, canonical: String?) {
        guard let raw else { return (false, nil) }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return (false, nil) }
        switch lower {
        case "default", "auto", "none", "reset", "默认":
            return (true, nil)
        case "red", "crimson", "scarlet", "红", "红色":
            return (true, "red")
        case "orange", "橙", "橙色", "橘", "橘色":
            return (true, "orange")
        case "yellow", "gold", "黄", "黄色":
            return (true, "yellow")
        case "amber", "琥珀", "琥珀色":
            return (true, "amber")
        case "green", "emerald", "lime", "绿", "绿色":
            return (true, "green")
        case "cyan", "aqua", "teal", "青", "青色", "天蓝":
            return (true, "cyan")
        case "blue", "cobalt", "蓝", "蓝色":
            return (true, "blue")
        case "purple", "violet", "indigo", "紫", "紫色":
            return (true, "purple")
        case "pink", "rose", "粉", "粉色", "粉红":
            return (true, "pink")
        case "magenta", "fuchsia", "洋红", "品红":
            return (true, "magenta")
        case "white", "白", "白色":
            return (true, "white")
        case "black", "黑", "黑色":
            return (true, "black")
        default:
            if lower.hasPrefix("#"), parseHexComponents(lower) != nil {
                return (true, lower)
            }
            return (false, nil)
        }
    }

    public static func backingTone(for canonicalColor: String?) -> BackingTone {
        guard let color = canonicalColor?.lowercased() else { return .adaptive }
        switch color {
        case "white", "yellow", "cyan":
            return .darkHighContrast
        case "black":
            return .lightHighContrast
        default:
            if color.hasPrefix("#"), let rgb = parseHexComponents(color) {
                let luma = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
                if luma >= 0.74 { return .darkHighContrast }
                if luma <= 0.18 { return .lightHighContrast }
            }
            return .adaptive
        }
    }

    public static func resolveSwiftUIColor(_ canonicalColor: String?, palette: GlassPalette) -> Color {
        _ = palette
        guard let color = canonicalColor?.lowercased() else {
            return Color.white.opacity(0.96)
        }
        if color.hasPrefix("#"), let rgb = parseHexComponents(color) {
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b, opacity: rgb.a)
        }
        switch color {
        case "red":    return Color(red: 1.00, green: 0.34, blue: 0.31)
        case "orange": return Color(red: 1.00, green: 0.64, blue: 0.18)
        case "yellow": return Color(red: 1.00, green: 0.87, blue: 0.22)
        case "amber":  return Color(red: 1.00, green: 0.76, blue: 0.18)
        case "green":  return Color(red: 0.26, green: 0.92, blue: 0.54)
        case "cyan":   return Color(red: 0.24, green: 0.90, blue: 1.00)
        case "blue":   return Color(red: 0.38, green: 0.74, blue: 1.00)
        case "purple": return Color(red: 0.76, green: 0.54, blue: 1.00)
        case "pink":   return Color(red: 1.00, green: 0.52, blue: 0.72)
        case "magenta": return Color(red: 0.90, green: 0.14, blue: 0.56)
        case "white":  return Color.white
        case "black":  return Color(red: 0.06, green: 0.07, blue: 0.10)
        default:       return Color.white.opacity(0.96)
        }
    }

    private static func parseHexComponents(_ lowerHex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        let digits = String(lowerHex.dropFirst())
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        switch digits.count {
        case 3:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            return (
                Double((v >> 8) & 0xF) / 15.0,
                Double((v >> 4) & 0xF) / 15.0,
                Double(v & 0xF) / 15.0,
                1.0
            )
        case 6:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            return (
                Double((v >> 16) & 0xFF) / 255.0,
                Double((v >> 8) & 0xFF) / 255.0,
                Double(v & 0xFF) / 255.0,
                1.0
            )
        case 8:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            return (
                Double((v >> 24) & 0xFF) / 255.0,
                Double((v >> 16) & 0xFF) / 255.0,
                Double((v >> 8) & 0xFF) / 255.0,
                Double(v & 0xFF) / 255.0
            )
        default:
            return nil
        }
    }
}

public struct ConversationNote: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let userPrompt: String
    public let assistantReply: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), userPrompt: String, assistantReply: String) {
        self.id = id
        self.timestamp = timestamp
        self.userPrompt = userPrompt
        self.assistantReply = assistantReply
    }
}

/// Dedicated lightweight observable model for real-time audio meter levels (`audioRMS` / `audioPeak`).
/// Isolates high-frequency (up to 60 Hz) microphone level updates out of top-level `AppState` so
/// unrelated SwiftUI views (`DesktopCanvasPanel`, `NarrationCapsulePanel`, `ComposerRootView`, etc.)
/// are never invalidated during live or silent listening.
///
/// Applies a silence deadband (`silenceDeadbandThreshold = 0.005`) and delta quantization so near-zero
/// room silence clamps cleanly to `0.0` with zero redundant `objectWillChange` broadcasts.
@MainActor
public final class AudioMeterModel: ObservableObject {
    public nonisolated static let silenceDeadbandThreshold: Float = 0.005
    public nonisolated static let minPublishDelta: Float = 0.002

    public private(set) var audioRMS: Float
    public private(set) var audioPeak: Float
    public private(set) var publishCount: UInt64 = 0

    public init(audioRMS: Float = 0.0, audioPeak: Float = 0.0) {
        self.audioRMS = Self.quantize(audioRMS)
        self.audioPeak = Self.quantize(audioPeak)
    }

    /// Clamps finite values below `silenceDeadbandThreshold` cleanly to `0.0` and bounds to `[0, 1]`.
    public nonisolated static func quantize(_ raw: Float) -> Float {
        guard raw.isFinite else { return 0.0 }
        let clamped = min(1.0, max(0.0, raw))
        return clamped < silenceDeadbandThreshold ? 0.0 : clamped
    }

    /// Pure deduplication and silence-deadband decision reusable on both audio callback threads
    /// (to avoid spawning redundant `MainActor` tasks during silence) and `MainActor` model updates.
    /// Only `audioRMS` drives SwiftUI views, so `shouldPublish` is gated strictly on `rmsChanged`
    /// (`audioPeak`-only fluctuations never trigger SwiftUI invalidations or `MainActor` hops).
    public nonisolated static func evaluateUpdate(
        previousRMS: Float,
        previousPeak: Float,
        rawRMS: Float,
        rawPeak: Float
    ) -> (shouldPublish: Bool, nextRMS: Float, nextPeak: Float) {
        _ = previousPeak
        let nextRMS = quantize(rawRMS)
        let nextPeak = quantize(rawPeak)

        let rmsChanged: Bool
        if nextRMS == 0.0 && previousRMS == 0.0 {
            rmsChanged = false
        } else if nextRMS == 0.0 || previousRMS == 0.0 {
            rmsChanged = true
        } else {
            rmsChanged = abs(nextRMS - previousRMS) >= minPublishDelta
        }

        return (
            shouldPublish: rmsChanged,
            nextRMS: rmsChanged ? nextRMS : previousRMS,
            nextPeak: nextPeak
        )
    }

    /// Updates `audioRMS` and `audioPeak`, emitting at most one `objectWillChange` broadcast —
    /// strictly when `audioRMS` meaningfully changes. `audioPeak` updates passively without
    /// invalidating SwiftUI observers.
    @discardableResult
    public func update(rms rawRMS: Float, peak rawPeak: Float) -> Bool {
        let decision = Self.evaluateUpdate(
            previousRMS: audioRMS,
            previousPeak: audioPeak,
            rawRMS: rawRMS,
            rawPeak: rawPeak
        )
        guard decision.shouldPublish else {
            audioPeak = decision.nextPeak
            return false
        }
        objectWillChange.send()
        audioRMS = decision.nextRMS
        audioPeak = decision.nextPeak
        publishCount &+= 1
        return true
    }

    @discardableResult
    public func setRMS(_ rawRMS: Float) -> Bool {
        update(rms: rawRMS, peak: audioPeak)
    }

    @discardableResult
    public func setPeak(_ rawPeak: Float) -> Bool {
        update(rms: audioRMS, peak: rawPeak)
    }

    public func reset() {
        _ = update(rms: 0.0, peak: 0.0)
    }
}

/// Central observable UI & session state shared by all native panels in a single process.
@MainActor
public final class AppState: ObservableObject {
    @Published public var phase: AgentPhase = .idle
    @Published public var isExpanded: Bool = true
    @Published public var isTextComposing: Bool = false
    @Published public var isVoiceActive: Bool = false
    @Published public var isVoiceDormant: Bool = false
    @Published public var isMuted: Bool = false
    @Published public var isDemoMode: Bool = false

    @Published public var voiceHotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    public var statusText: String = "就绪 · \(EnvConfig.shared.voiceHotkeyDisplayLabel) 唤醒"
    public var backendLabel: String = "Voice Live"
    @Published public var composerText: String = ""
    public var liveTranscript: String = ""
    @Published public var streamingAnswer: String = ""
    @Published public var isStreamingAnswer: Bool = false
    /// True when the current `streamingAnswer` came from natural-language prose narration
    /// (as opposed to visual-only `ink text1` / `label` mirroring for evals & notes).
    @Published public var streamingAnswerIsProse: Bool = false
    /// Monotonic revision bumped whenever a new prose narration chunk arrives so identical
    /// strings in subsequent steps still re-trigger display while already-dismissed text never replays.
    @Published public var streamingAnswerRevision: UInt64 = 0
    /// True when the bottom narration capsule sits over a dark backdrop (`luma < 0.35`) and should
    /// render a pure white `#FFFFFF` pill with black text & black inner dot; `false` renders a pure
    /// black `#000000` pill with white text & white inner dot (matching `ink text1` contrast 1:1).
    @Published public var narrationUsesLightPill: Bool = false
    /// True when the current turn emitted a formal visual answer (`ink text1` or `platter` + `label`).
    @Published public var currentTurnHasFormalVisualAnswer: Bool = false
    /// Monotonic active-interrupt trigger for the bottom narration capsule (67ms wipe exit).
    @Published public var narrationInterruptEvent: (nonce: UInt64, reason: NarrationInterruptReason)? = nil
    @Published public var lastError: String? = nil

    private var narrationInterruptCounter: UInt64 = 0

    public func publishProseNarration(
        _ text: String,
        isStreaming: Bool,
        usesLightPill: Bool? = nil
    ) {
        if let usesLightPill {
            narrationUsesLightPill = usesLightPill
        }
        streamingAnswerIsProse = true
        streamingAnswer = text
        isStreamingAnswer = isStreaming
        streamingAnswerRevision &+= 1
    }

    public func requestNarrationInterrupt(_ reason: NarrationInterruptReason) {
        narrationInterruptCounter &+= 1
        narrationInterruptEvent = (nonce: narrationInterruptCounter, reason: reason)
    }

    /// Live visible screen rect of the floating Composer HUD in CoreGraphics top-left display
    /// coordinates (transparent shadow padding stripped; `nil` when hidden). Kept non-`@Published`
    /// so dragging/animating the HUD never triggers redundant SwiftUI invalidations.
    public var composerScreenRectCG: CGRect? = nil

    /// Dedicated lightweight audio meter observable (observed only by the orb & composing audio dots)
    /// so 60Hz mic level updates never fire top-level `AppState.objectWillChange`.
    public let audioMeter = AudioMeterModel()

    /// Backward-compatible accessors forwarding to `audioMeter` without invalidating top-level `AppState`.
    public var audioRMS: Float {
        get { audioMeter.audioRMS }
        set { audioMeter.setRMS(newValue) }
    }

    public var audioPeak: Float {
        get { audioMeter.audioPeak }
        set { audioMeter.setPeak(newValue) }
    }

    // Desktop Canvas overlays & window-attachment lifecycle (`windowAtAttachment`)
    @Published public var highlights: [ScreenHighlight] = []
    @Published public var clickRipples: [ClickRipple] = []
    @Published public var drawnShapes: [DrawnShape] = []
    @Published public var floatingLabels: [FloatingLabel] = []
    @Published public var glassPlatters: [GlassPlatter] = []
    @Published public var floatingCanvases: [FloatingCanvasWindow] = []
    public var inkBackgroundOn: Bool = false
    public var inkBackgroundColor: DrawnShapeColor? = nil
    /// Target floating canvas ID when `ink bg on [COLOR]` was invoked while a canvas is active (`nil` = desktop overlay);
    /// tracks per-label `ink text1` pill state (never renders a fullscreen or full-canvas blackout backdrop).
    public var inkBackgroundCanvasID: String? = nil
    /// PID of the currently active external macOS application (drives `windowAtAttachment` auto-hide/restore).
    @Published public var activeExternalAppPID: pid_t? = nil

    private var shapeExpiryTasks: [UUID: Task<Void, Never>] = [:]
    private var shapeStaggerScheduler = ShapeStaggerScheduler()
    private var autoLabelSeq: Int = 0
    private var autoPlatterSeq: Int = 0
    private var autoCanvasSeq: Int = 0

    // Multi-display preferences & active capture display state
    public static let followsDisplaysDefaultsKey = "skydive.followsDisplays"
    public static let singleDisplayDefaultsKey = "skydive.singleDisplay"
    public static let selectedDisplayIDDefaultsKey = "skydive.selectedDisplayID"

    private let userDefaults: UserDefaults

    @Published public var followsDisplays: Bool {
        didSet {
            userDefaults.set(followsDisplays, forKey: Self.followsDisplaysDefaultsKey)
        }
    }
    @Published public var singleDisplayMode: Bool {
        didSet {
            userDefaults.set(singleDisplayMode, forKey: Self.singleDisplayDefaultsKey)
        }
    }
    @Published public var selectedDisplayID: CGDirectDisplayID? {
        didSet {
            if let id = selectedDisplayID, id != 0 {
                userDefaults.set(NSNumber(value: id), forKey: Self.selectedDisplayIDDefaultsKey)
            } else {
                userDefaults.removeObject(forKey: Self.selectedDisplayIDDefaultsKey)
            }
        }
    }
    @Published public var isPeekingDisplay: Bool = false
    @Published public var activeCapturedDisplayID: CGDirectDisplayID = 0

    // Independent Agent Cursor overlay
    @Published public var agentCursorVisible: Bool = false
    @Published public var agentCursorTarget: CGPoint = CGPoint(x: 640, y: 400)
    @Published public var agentCursorAngleDegrees: Double = 0.0
    @Published public var agentCursorClickPulse: UInt64 = 0
    @Published public var cursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved()

    // Notes & Permissions
    @Published public var notes: [ConversationNote] = []
    @Published public var permissions: PermissionStatus = Permissions.current()

    // Action callbacks wired by AppController
    public var onToggleVoice: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onSubmitText: ((String) -> Void)?
    public var onFocusText: (() -> Void)?
    public var onReleaseFocus: (() -> Void)?
    public var onDismissOverlay: (() -> Void)?
    public var onFloatingLabelDismissed: ((String) -> Void)?
    public var onGlassPlatterDismissed: ((_ platterID: String, _ removedLabelIDs: [String]) -> Void)?
    public var onGlassPlatterMoved: ((_ platterID: String, _ newScreenRect: CGRect, _ movedLabels: [(id: String, x: Double, y: Double)]) -> Void)?
    public var onOpenNotes: (() -> Void)?
    public var onOpenPermissions: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init(
        cursorSpeedPreset: CursorSpeedPreset? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        let savedFollows = userDefaults.object(forKey: Self.followsDisplaysDefaultsKey) as? Bool ?? true
        let savedSingle = userDefaults.object(forKey: Self.singleDisplayDefaultsKey) as? Bool ?? false
        let savedSelectedID: CGDirectDisplayID? = {
            guard let num = userDefaults.object(forKey: Self.selectedDisplayIDDefaultsKey) as? NSNumber else {
                return nil
            }
            let raw = num.uint32Value
            return raw != 0 ? CGDirectDisplayID(raw) : nil
        }()
        self._followsDisplays = Published(initialValue: savedFollows)
        self._singleDisplayMode = Published(initialValue: savedSingle)
        self._selectedDisplayID = Published(initialValue: savedSelectedID)
        if let cursorSpeedPreset {
            self.cursorSpeedPreset = cursorSpeedPreset
        }
    }

    public func setCursorSpeedPreset(_ preset: CursorSpeedPreset, persist: Bool = true) {
        cursorSpeedPreset = preset
        if persist {
            preset.save()
        }
    }

    public func refreshPermissions() {
        permissions = Permissions.current()
    }

    public func addHighlight(screenRect: CGRect, caption: String) {
        let hl = ScreenHighlight(screenRect: screenRect, caption: caption)
        if highlights.count >= 6 {
            highlights.removeFirst()
        }
        highlights.append(hl)
    }

    public func clearHighlights() {
        highlights.removeAll()
    }

    public func triggerClickRipple(at point: CGPoint) {
        agentCursorClickPulse &+= 1
        let ripple = ClickRipple(screenPoint: point)
        clickRipples.append(ripple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.clickRipples.removeAll { $0.id == ripple.id }
        }
    }

    public static let maxDrawnShapes = 128

    /// Pure visibility predicate for `windowAtAttachment`: overlays bound to `attachedAppPID`
    /// stay visible only while that external app is active (unbound overlays remain visible everywhere).
    public nonisolated static func isAttachmentVisible(
        attachedAppPID: pid_t?,
        activeExternalAppPID: pid_t?
    ) -> Bool {
        guard let attached = attachedAppPID, attached > 0 else { return true }
        guard let active = activeExternalAppPID, active > 0 else { return true }
        return attached == active
    }

    public var visibleDesktopShapes: [DrawnShape] {
        drawnShapes.filter {
            $0.canvasID == nil && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public var visibleDesktopLabels: [FloatingLabel] {
        floatingLabels.filter {
            $0.canvasID == nil && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public var visibleDesktopPlatters: [GlassPlatter] {
        glassPlatters.filter {
            $0.canvasID == nil && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public func shapes(forCanvas canvasID: String) -> [DrawnShape] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return drawnShapes.filter { $0.canvasID?.lowercased() == key }
    }

    public func labels(forCanvas canvasID: String) -> [FloatingLabel] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return floatingLabels.filter { $0.canvasID?.lowercased() == key }
    }

    public func platters(forCanvas canvasID: String) -> [GlassPlatter] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return glassPlatters.filter { $0.canvasID?.lowercased() == key }
    }

    public func shapes(forDisplay displayID: CGDirectDisplayID) -> [DrawnShape] {
        drawnShapes.filter { $0.canvasID == nil && $0.displayID == displayID }
    }

    public func labels(forDisplay displayID: CGDirectDisplayID) -> [FloatingLabel] {
        floatingLabels.filter { $0.canvasID == nil && $0.displayID == displayID }
    }

    public func platters(forDisplay displayID: CGDirectDisplayID) -> [GlassPlatter] {
        glassPlatters.filter { $0.canvasID == nil && $0.displayID == displayID }
    }

    public func addShape(_ shape: DrawnShape) {
        // In-place update when an explicit `shapeID` already exists on the same canvas.
        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !sid.isEmpty,
           let existingIdx = drawnShapes.firstIndex(where: {
               $0.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sid
                   && ($0.canvasID?.lowercased() == shape.canvasID?.lowercased())
           }) {
            let existing = drawnShapes[existingIdx]
            let updated = shape.withID(existing.id, animationDelay: 0.0)
            drawnShapes[existingIdx] = updated
            return
        }

        if drawnShapes.count >= Self.maxDrawnShapes {
            let removed = drawnShapes.removeFirst()
            shapeExpiryTasks[removed.id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: removed.id)
        }
        let effectiveDelay = shape.animationDelay > 0
            ? shape.animationDelay
            : shapeStaggerScheduler.nextDelay(now: ProcessInfo.processInfo.systemUptime)
        let staged = shape.withAnimationDelay(effectiveDelay)
        drawnShapes.append(staged)

        if let duration = staged.durationSeconds, duration > 0 {
            let shapeID = staged.id
            let ns = UInt64(duration * 1_000_000_000)
            shapeExpiryTasks[shapeID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled else { return }
                self?.removeShape(id: shapeID)
            }
        }
    }

    public func removeShapes(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            shapeExpiryTasks[id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: id)
        }
        drawnShapes.removeAll { ids.contains($0.id) }
        if drawnShapes.isEmpty {
            shapeStaggerScheduler.reset()
        }
    }

    /// B9: Upserts a live-streaming polyline shape by stable `id` so tokens grow the stroke smoothly in place.
    public func upsertStreamingShape(id: UUID, shape: DrawnShape) {
        let anchored = shape.withID(id, animationDelay: 0.0)
        if let idx = drawnShapes.firstIndex(where: { $0.id == id }) {
            drawnShapes[idx] = anchored
        } else {
            if drawnShapes.count >= Self.maxDrawnShapes {
                let removed = drawnShapes.removeFirst()
                shapeExpiryTasks[removed.id]?.cancel()
                shapeExpiryTasks.removeValue(forKey: removed.id)
            }
            drawnShapes.append(anchored)
        }
        if let duration = anchored.durationSeconds, duration > 0 {
            shapeExpiryTasks[id]?.cancel()
            let ns = UInt64(duration * 1_000_000_000)
            shapeExpiryTasks[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled else { return }
                self?.removeShape(id: id)
            }
        }
    }

    public func removeShape(id: UUID) {
        shapeExpiryTasks[id]?.cancel()
        shapeExpiryTasks.removeValue(forKey: id)
        drawnShapes.removeAll { $0.id == id }
    }

    @discardableResult
    public func undoLastShape() -> DrawnShape? {
        guard let last = drawnShapes.popLast() else { return nil }
        shapeExpiryTasks[last.id]?.cancel()
        shapeExpiryTasks.removeValue(forKey: last.id)
        return last
    }

    nonisolated public static let defaultLabelReferenceSize = CGSize(width: 1280, height: 720)

    nonisolated public static func resolveLabelReferenceSize(_ referenceSize: CGSize?) -> CGSize {
        if let ref = referenceSize, ref.width.isFinite, ref.height.isFinite, ref.width > 0, ref.height > 0 {
            return ref
        }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        if mainBounds.width > 0, mainBounds.height > 0 {
            return mainBounds.size
        }
        return defaultLabelReferenceSize
    }

    /// Normalizes floating label `(x, y)` coordinates, automatically converting pixel coordinates
    /// (`x > 1.0` or `y > 1.0`) by dividing by `referenceSize` (defaulting to active/main screen size
    /// or `1280×720`) before clamping into `[0.02, 0.98]` × `[0.02, 0.96]`.
    /// Values already in `[0.0, 1.0]` are preserved verbatim (clamped to the safe inset range).
    nonisolated public static func normalizeLabelCoordinate(
        x: Double,
        y: Double,
        referenceSize: CGSize? = nil
    ) -> (x: Double, y: Double) {
        let resolvedX: Double
        let resolvedY: Double
        if x > 1.0 || y > 1.0 {
            let ref = resolveLabelReferenceSize(referenceSize)
            resolvedX = x / Double(ref.width)
            resolvedY = y / Double(ref.height)
        } else {
            resolvedX = x
            resolvedY = y
        }
        let clampedX = min(0.98, max(0.02, resolvedX.isFinite ? resolvedX : 0.5))
        let clampedY = min(0.96, max(0.02, resolvedY.isFinite ? resolvedY : 0.25))
        return (clampedX, clampedY)
    }

    public static let maxFloatingLabels = 48

    @discardableResult
    public func upsertFloatingLabel(
        id rawID: String? = nil,
        text: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        color: String? = nil,
        size: String? = nil,
        style: String? = nil,
        fontName: String? = nil,
        emphasized: Bool? = nil,
        backing: LabelBackingStyle? = nil,
        backgroundColor: String? = nil,
        anchorTopLeft: Bool? = nil,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        referenceSize: CGSize? = nil,
        displayID: CGDirectDisplayID? = nil
    ) -> FloatingLabel? {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoLabelSeq += 1
            normalizedID = "lbl_\(autoLabelSeq)"
        }

        let effectiveRefSize: CGSize = {
            if let ref = referenceSize, ref.width.isFinite, ref.height.isFinite, ref.width > 0, ref.height > 0 {
                return ref
            }
            if let activeSize = ActiveDisplayResolver.currentActiveScreen()?.frame.size,
               activeSize.width > 0, activeSize.height > 0 {
                return activeSize
            }
            return Self.resolveLabelReferenceSize(nil)
        }()

        let normalizedX: Double?
        let normalizedY: Double?
        if let rawX = x, let rawY = y {
            let pair = Self.normalizeLabelCoordinate(x: rawX, y: rawY, referenceSize: effectiveRefSize)
            normalizedX = pair.x
            normalizedY = pair.y
        } else if let rawX = x {
            let rx = rawX > 1.0 ? (rawX / Double(effectiveRefSize.width)) : rawX
            normalizedX = min(0.98, max(0.02, rx.isFinite ? rx : 0.5))
            normalizedY = nil
        } else if let rawY = y {
            let ry = rawY > 1.0 ? (rawY / Double(effectiveRefSize.height)) : rawY
            normalizedX = nil
            normalizedY = min(0.96, max(0.02, ry.isFinite ? ry : 0.25))
        } else {
            normalizedX = nil
            normalizedY = nil
        }

        let parsedColor: (recognized: Bool, canonical: String?) = color.map {
            AnswerStyleResolver.normalizeColor($0)
        } ?? (false, nil)
        let parsedStyle = LabelFontStyle.parse(style)
        let parsedSize: CGFloat? = {
            if let s = size, let numeric = AnswerStyleResolver.parseFontSize(s) {
                return CGFloat(min(Double(FloatingLabel.maxFontSize), max(Double(FloatingLabel.minFontSize), Double(numeric))))
            }
            if let s = size, let styleFromSize = LabelFontStyle.parse(s) {
                return styleFromSize.defaultPointSize
            }
            if let parsedStyle {
                return parsedStyle.defaultPointSize
            }
            return nil
        }()
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCanvas = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil

        if let idx = floatingLabels.firstIndex(where: { $0.id == normalizedID }) {
            var existing = floatingLabels[idx]
            if let text {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { existing.text = trimmed }
            }
            if let normalizedX { existing.x = normalizedX }
            if let normalizedY { existing.y = normalizedY }
            if parsedColor.recognized { existing.color = parsedColor.canonical }
            if let parsedStyle { existing.fontStyle = parsedStyle }
            if let parsedSize { existing.fontSize = parsedSize }
            if let fontName {
                let trimmedFont = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
                existing.fontName = trimmedFont.isEmpty ? nil : trimmedFont
            }
            if let emphasized { existing.emphasized = emphasized }
            if let backing { existing.backing = backing }
            if let backgroundColor {
                let trimmedBG = backgroundColor.trimmingCharacters(in: .whitespacesAndNewlines)
                existing.backgroundColor = trimmedBG.isEmpty ? nil : trimmedBG
            } else if backing == .off {
                existing.backgroundColor = nil
            }
            if let anchorTopLeft { existing.anchorTopLeft = anchorTopLeft }
            if let resolvedCanvas { existing.canvasID = resolvedCanvas }
            if let attachedAppPID, attachedAppPID > 0 { existing.attachedAppPID = attachedAppPID }
            if let displayID, displayID != 0 { existing.displayID = displayID }
            floatingLabels[idx] = existing
            return existing
        }

        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedText = trimmedText.isEmpty ? trimmedRawID : trimmedText
        guard !resolvedText.isEmpty else { return nil }

        if floatingLabels.count >= Self.maxFloatingLabels {
            floatingLabels.removeFirst()
        }
        let created = FloatingLabel(
            id: normalizedID,
            text: resolvedText,
            x: normalizedX ?? 0.5,
            y: normalizedY ?? 0.25,
            color: parsedColor.recognized ? parsedColor.canonical : nil,
            fontSize: parsedSize ?? parsedStyle?.defaultPointSize ?? FloatingLabel.defaultFontSize,
            fontStyle: parsedStyle,
            fontName: fontName,
            emphasized: emphasized ?? false,
            backing: backing ?? .off,
            backgroundColor: backgroundColor,
            anchorTopLeft: anchorTopLeft ?? false,
            canvasID: resolvedCanvas,
            attachedAppPID: attachedAppPID,
            displayID: displayID
        )
        floatingLabels.append(created)
        return created
    }

    @discardableResult
    public func removeFloatingLabel(id rawID: String) -> Bool {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        let before = floatingLabels.count
        floatingLabels.removeAll { $0.id == normalizedID }
        return floatingLabels.count != before
    }

    public func clearFloatingLabels(canvasID: String? = nil) {
        if let canvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !canvas.isEmpty {
            floatingLabels.removeAll { $0.canvasID?.lowercased() == canvas }
        } else {
            floatingLabels.removeAll()
        }
    }

    // MARK: - Liquid Glass Backing Platters (`platter`)

    public static let maxGlassPlatters = 16

    @discardableResult
    public func upsertGlassPlatter(
        id rawID: String? = nil,
        screenRect: CGRect,
        tint: DrawnShapeColor? = nil,
        cornerRadius: CGFloat = 22.0,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        displayID: CGDirectDisplayID? = nil
    ) -> GlassPlatter {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoPlatterSeq += 1
            normalizedID = "platter_\(autoPlatterSeq)"
        }
        let platter = GlassPlatter(
            id: normalizedID,
            screenRect: screenRect,
            tint: tint,
            cornerRadius: cornerRadius,
            canvasID: canvasID,
            attachedAppPID: attachedAppPID,
            displayID: displayID
        )
        if let idx = glassPlatters.firstIndex(where: { $0.id == normalizedID }) {
            glassPlatters[idx] = platter
        } else {
            if glassPlatters.count >= Self.maxGlassPlatters {
                glassPlatters.removeFirst()
            }
            glassPlatters.append(platter)
        }
        return platter
    }

    public func moveGlassPlatter(
        id rawID: String,
        toScreenOrigin origin: CGPoint,
        desktopBounds: CGRect? = nil
    ) {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let idx = glassPlatters.firstIndex(where: { $0.id == normalizedID }) else { return }
        let oldRect = glassPlatters[idx].screenRect
        var updated = glassPlatters[idx]
        updated.screenRect.origin = origin
        glassPlatters[idx] = updated

        var movedLabels: [(id: String, x: Double, y: Double)] = []
        if updated.canvasID == nil,
           let bounds = desktopBounds,
           bounds.width > 1, bounds.height > 1 {
            let dxNorm = Double((origin.x - oldRect.origin.x) / bounds.width)
            let dyNorm = Double((origin.y - oldRect.origin.y) / bounds.height)
            let hitRect = oldRect.insetBy(dx: -4, dy: -4)
            for i in floatingLabels.indices where floatingLabels[i].canvasID == nil {
                let lx = bounds.minX + CGFloat(floatingLabels[i].x) * bounds.width
                let ly = bounds.minY + CGFloat(floatingLabels[i].y) * bounds.height
                if hitRect.contains(CGPoint(x: lx, y: ly)) {
                    floatingLabels[i].x = min(1.0, max(0.0, floatingLabels[i].x + dxNorm))
                    floatingLabels[i].y = min(1.0, max(0.0, floatingLabels[i].y + dyNorm))
                    movedLabels.append((id: floatingLabels[i].id, x: floatingLabels[i].x, y: floatingLabels[i].y))
                }
            }
        }
        if updated.canvasID == nil {
            onGlassPlatterMoved?(normalizedID, updated.screenRect, movedLabels)
        }
    }

    @discardableResult
    public func removeGlassPlatter(id rawID: String, desktopBounds: CGRect? = nil) -> Bool {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        let removedRects = glassPlatters
            .filter { $0.id == normalizedID && $0.canvasID == nil }
            .map(\.screenRect)
        let before = glassPlatters.count
        glassPlatters.removeAll { $0.id == normalizedID }
        let didRemove = (glassPlatters.count != before)
        var removedLabelIDs: [String] = []
        if !removedRects.isEmpty,
           let bounds = desktopBounds,
           bounds.width > 1, bounds.height > 1 {
            floatingLabels.removeAll { label in
                guard label.canvasID == nil else { return false }
                let pt = CGPoint(
                    x: bounds.minX + CGFloat(label.x) * bounds.width,
                    y: bounds.minY + CGFloat(label.y) * bounds.height
                )
                let enclosed = removedRects.contains { $0.insetBy(dx: -4, dy: -4).contains(pt) }
                if enclosed {
                    removedLabelIDs.append(label.id)
                }
                return enclosed
            }
        }
        if didRemove {
            onGlassPlatterDismissed?(normalizedID, removedLabelIDs)
        }
        return didRemove
    }

    public func clearGlassPlatters(canvasID: String? = nil) {
        if let canvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !canvas.isEmpty {
            glassPlatters.removeAll { $0.canvasID?.lowercased() == canvas }
        } else {
            glassPlatters.removeAll()
        }
    }

    // MARK: - Standalone Floating Whiteboard Canvases (`canvas` / `canvas.list`)

    public static let maxFloatingCanvases = 6

    @discardableResult
    public func openFloatingCanvas(
        id rawID: String? = nil,
        title: String? = nil,
        screenRect: CGRect? = nil
    ) -> FloatingCanvasWindow {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoCanvasSeq += 1
            normalizedID = "canvas_\(autoCanvasSeq)"
        }

        let resolvedRect: CGRect = screenRect ?? {
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let w: CGFloat = min(560, max(360, bounds.width * 0.40))
            let h: CGFloat = min(400, max(280, bounds.height * 0.46))
            let offset = CGFloat(floatingCanvases.count % 4) * 28.0
            return CGRect(
                x: bounds.midX - w * 0.5 + offset,
                y: bounds.midY - h * 0.5 + offset,
                width: w,
                height: h
            )
        }()
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : normalizedID

        if let idx = floatingCanvases.firstIndex(where: { $0.id == normalizedID }) {
            var existing = floatingCanvases[idx]
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let screenRect {
                existing.screenRect = screenRect
            }
            floatingCanvases[idx] = existing
            return existing
        }

        if floatingCanvases.count >= Self.maxFloatingCanvases {
            let evicted = floatingCanvases.removeFirst()
            clearCanvasContents(canvasID: evicted.id)
        }
        let created = FloatingCanvasWindow(id: normalizedID, title: resolvedTitle, screenRect: resolvedRect)
        floatingCanvases.append(created)
        return created
    }

    public func moveFloatingCanvas(id rawID: String, toScreenRect rect: CGRect) {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let idx = floatingCanvases.firstIndex(where: { $0.id == normalizedID }) else { return }
        var updated = floatingCanvases[idx]
        updated.screenRect = rect
        floatingCanvases[idx] = updated
    }

    private func clearCanvasContents(canvasID: String) {
        let key = canvasID.lowercased()
        let idsToRemove = Set(drawnShapes.filter { $0.canvasID?.lowercased() == key }.map(\.id))
        removeShapes(ids: idsToRemove)
        clearFloatingLabels(canvasID: key)
        clearGlassPlatters(canvasID: key)
    }

    @discardableResult
    public func closeFloatingCanvas(id rawID: String? = nil) -> Int {
        let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if trimmed.isEmpty || trimmed == "all" {
            let count = floatingCanvases.count
            for board in floatingCanvases {
                clearCanvasContents(canvasID: board.id)
            }
            floatingCanvases.removeAll()
            return count
        }
        guard let idx = floatingCanvases.firstIndex(where: { $0.id == trimmed }) else { return 0 }
        let removed = floatingCanvases.remove(at: idx)
        clearCanvasContents(canvasID: removed.id)
        return 1
    }

    /// Precisely clears shapes matching `identifier` (`group`, `shapeID`, or UUID); clears all when `identifier == nil`.
    /// Returns the number of shapes removed.
    @discardableResult
    public func clearShapes(matching identifier: String?) -> Int {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            let count = drawnShapes.count
            clearShapes()
            return count
        }
        var removedCount = 0
        var remaining: [DrawnShape] = []
        remaining.reserveCapacity(drawnShapes.count)
        for shape in drawnShapes {
            if shape.matchesIdentifier(raw) {
                shapeExpiryTasks[shape.id]?.cancel()
                shapeExpiryTasks.removeValue(forKey: shape.id)
                removedCount += 1
            } else {
                remaining.append(shape)
            }
        }
        if removedCount > 0 {
            drawnShapes = remaining
            if drawnShapes.isEmpty {
                shapeStaggerScheduler.reset()
            }
        }
        return removedCount
    }

    /// Clears only drawn canvas shapes without touching floating labels.
    public func clearShapesOnly() {
        for task in shapeExpiryTasks.values {
            task.cancel()
        }
        shapeExpiryTasks.removeAll()
        shapeStaggerScheduler.reset()
        drawnShapes.removeAll()
    }

    public func clearShapes() {
        clearShapesOnly()
        clearFloatingLabels()
        clearGlassPlatters()
        inkBackgroundOn = false
        inkBackgroundColor = nil
        inkBackgroundCanvasID = nil
    }

    /// Resets transient canvas overlays, drawn shapes, labels, platters, canvases, and answer state between automated eval cases.
    public func resetCanvasAndTransientUI() {
        clearShapes()
        clearFloatingLabels()
        clearGlassPlatters()
        _ = closeFloatingCanvas(id: "all")
        clearHighlights()
        clickRipples.removeAll()
        isPeekingDisplay = false
        agentCursorVisible = false
        streamingAnswer = ""
        isStreamingAnswer = false
        streamingAnswerIsProse = false
        narrationUsesLightPill = false
        currentTurnHasFormalVisualAnswer = false
        requestNarrationInterrupt(.clearCommand)
        liveTranscript = ""
        composerText = ""
        lastError = nil
        isTextComposing = false
        phase = .idle
        statusText = "就绪 · \(voiceHotkeyLabel) 唤醒"
    }

    public func appendNote(user: String, assistant: String) {
        let entry = ConversationNote(userPrompt: user, assistantReply: assistant)
        notes.insert(entry, at: 0)
        if notes.count > 80 {
            notes.removeLast(notes.count - 80)
        }
    }

    /// Populates realistic showcase state for `--demo-ui` visual verification.
    public func applyDemoState(variant: String = "full") {
        isDemoMode = true
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        switch variant {
        case "listening":
            phase = .listening
            isExpanded = true
            isTextComposing = false
            isVoiceActive = true
            audioRMS = 0.52
            audioPeak = 0.78
            statusText = "正在聆听…"
            liveTranscript = "帮我总结今天下午的日程安排并标注重要会议"
        case "composing":
            phase = .composing
            isExpanded = true
            isTextComposing = true
            isVoiceActive = false
            composerText = "帮我检查当前页面有哪些待办事项？"
            statusText = "键入指令 · Enter 发送"
        case "orb":
            phase = .idle
            isExpanded = false
            isTextComposing = false
            isVoiceActive = false
            audioRMS = 0.14
            statusText = "就绪"
        default: // "full" showcase
            phase = .working
            isExpanded = true
            isTextComposing = false
            audioRMS = 0.42
            audioPeak = 0.65
            statusText = "点击 日历 · 下午日程"
            let demoReply = "已为你扫描今日日历与待办事项：\n1. 14:00 架构评审会（需提前 10 分钟打开设计文档）\n2. 16:30 Copilot Skydive 原生版验收"
            streamingAnswer = demoReply
            let platterRect = CGRect(
                x: screen.midX - 240,
                y: screen.height * 0.66,
                width: 480,
                height: 112
            )
            upsertGlassPlatter(
                id: "demo_reply_bg",
                screenRect: platterRect,
                tint: DrawnShapeColor.parse("black"),
                cornerRadius: 18
            )
            upsertFloatingLabel(
                id: "demo_reply_text",
                text: demoReply,
                x: Double((platterRect.minX + 16) / max(1, screen.width)),
                y: Double((platterRect.minY + 14) / max(1, screen.height)),
                color: "white",
                style: "body",
                backing: .off,
                anchorTopLeft: true
            )
            highlights = [
                ScreenHighlight(
                    screenRect: CGRect(x: screen.width * 0.14, y: screen.height * 0.28, width: 290, height: 110),
                    caption: "关键会议入口 · 14:00 架构评审"
                )
            ]
            agentCursorVisible = true
            agentCursorTarget = CGPoint(x: screen.width * 0.14 + 145, y: screen.height * 0.28 + 55)
            triggerClickRipple(at: agentCursorTarget)
        }
    }
}
