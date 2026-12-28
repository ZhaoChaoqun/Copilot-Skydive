import AppKit
import CoreGraphics
import Foundation
import SwiftUI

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

public enum ClickEffectStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case aurora
    case spark
    case classic
    case off

    public static let userDefaultsKey = "CopilotSkydive.ClickEffectStyle"

    public var menuTitle: String {
        switch self {
        case .aurora: return "极光冲击波（Aurora）"
        case .spark: return "星火冲击波（Spark）"
        case .classic: return "简约涟漪（Classic）"
        case .off: return "关闭"
        }
    }

    public var defaultDuration: TimeInterval {
        switch self {
        case .aurora, .spark: return 1.05
        case .classic: return 0.85
        case .off: return 0.0
        }
    }

    public static func loadSaved(defaults: UserDefaults = .standard) -> ClickEffectStyle {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let style = ClickEffectStyle(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return .aurora
        }
        return style
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

public struct ClickRipple: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Global top-left screen coordinates (CoreGraphics coordinate system).
    public var screenPoint: CGPoint
    /// Global CG top-left bounds of the clicked external app window (`nil` falls back to display bounds).
    public var targetWindowRect: CGRect?
    /// Whether the backdrop around `screenPoint` is dark (switches calibrated Aurora/Spark light/dark palettes).
    public var isDarkBackdrop: Bool
    public var style: ClickEffectStyle
    public let createdAt: Date
    public var duration: TimeInterval

    public init(
        id: UUID = UUID(),
        screenPoint: CGPoint,
        targetWindowRect: CGRect? = nil,
        isDarkBackdrop: Bool = false,
        style: ClickEffectStyle = .aurora,
        createdAt: Date = Date(),
        duration: TimeInterval? = nil
    ) {
        self.id = id
        self.screenPoint = screenPoint
        self.targetWindowRect = targetWindowRect
        self.isDarkBackdrop = isDarkBackdrop
        self.style = style
        self.createdAt = createdAt
        if let explicit = duration, explicit.isFinite {
            self.duration = max(0.0, explicit)
        } else {
            self.duration = style.defaultDuration
        }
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

/// Normalizes a CoreGraphics display ID so `0` (legacy/untagged) and `nil` map identically to `nil`.
public func normalizedDisplayID(_ raw: CGDirectDisplayID?) -> CGDirectDisplayID? {
    guard let raw, raw != 0 else { return nil }
    return raw
}

/// Origin layer of a projected `FloatingLabel`, distinguishing vector `label` drawings from `ink text1` replies
/// without relying on string ID prefixes.
public enum FloatingLabelSource: String, Codable, Equatable, Sendable {
    case drawing
    case ink
}

/// Composite semantic identity for `FloatingLabel` reconciliation and SwiftUI view identity so
/// same-ID `.drawing` and `.ink` labels or same-ID labels across distinct canvases/displays never collide.
public struct FloatingLabelSemanticKey: Hashable, Sendable {
    public let source: FloatingLabelSource
    public let id: String
    public let canvasID: String?
    public let displayID: CGDirectDisplayID?

    public init(
        source: FloatingLabelSource,
        id: String,
        canvasID: String? = nil,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.source = source
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.canvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        self.displayID = self.canvasID == nil ? normalizedDisplayID(displayID) : nil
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
    /// `true` while an incremental `ink text1` overlay is actively receiving SSE text deltas before newline finalization.
    public var isStreaming: Bool
    /// Origin layer (`.drawing` for vector `label` drawings, `.ink` for `ink text1` overlays).
    public var source: FloatingLabelSource
    /// Optional explicit persistent name for named `ink text1 ... id <name>` pills (`nil` for unnamed turn replies).
    public var persistentName: String?
    /// `true` when opted into live 30fps Apple Vision face tracking (`track=face`).
    public var trackFace: Bool
    /// Optional shared face-tracking anchor identifier (defaults to `id` when `trackFace == true`).
    public var faceAnchorID: String?

    public var resolvedFaceAnchorID: String? {
        guard trackFace else { return nil }
        if let custom = faceAnchorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !custom.isEmpty {
            return custom
        }
        return id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public var semanticKey: FloatingLabelSemanticKey {
        FloatingLabelSemanticKey(
            source: source,
            id: id,
            canvasID: canvasID,
            displayID: displayID
        )
    }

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
        displayID: CGDirectDisplayID? = nil,
        isStreaming: Bool = false,
        source: FloatingLabelSource = .drawing,
        persistentName: String? = nil,
        trackFace: Bool = false,
        faceAnchorID: String? = nil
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
        self.displayID = normalizedDisplayID(displayID)
        self.isStreaming = isStreaming
        self.source = source
        let trimmedName = persistentName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.persistentName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        self.trackFace = trackFace
        let trimmedAnchor = faceAnchorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.faceAnchorID = (trimmedAnchor?.isEmpty == false) ? trimmedAnchor : nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, x, y, color, fontSize, fontStyle, fontName, emphasized
        case backing, backgroundColor, anchorTopLeft, canvasID, attachedAppPID, displayID, isStreaming, source
        case persistentName, trackFace, faceAnchorID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            text: try c.decode(String.self, forKey: .text),
            x: try c.decode(Double.self, forKey: .x),
            y: try c.decode(Double.self, forKey: .y),
            color: try c.decodeIfPresent(String.self, forKey: .color),
            fontSize: try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? FloatingLabel.defaultFontSize,
            fontStyle: try c.decodeIfPresent(LabelFontStyle.self, forKey: .fontStyle),
            fontName: try c.decodeIfPresent(String.self, forKey: .fontName),
            emphasized: try c.decodeIfPresent(Bool.self, forKey: .emphasized) ?? false,
            backing: try c.decodeIfPresent(LabelBackingStyle.self, forKey: .backing) ?? .off,
            backgroundColor: try c.decodeIfPresent(String.self, forKey: .backgroundColor),
            anchorTopLeft: try c.decodeIfPresent(Bool.self, forKey: .anchorTopLeft) ?? false,
            canvasID: try c.decodeIfPresent(String.self, forKey: .canvasID),
            attachedAppPID: try c.decodeIfPresent(pid_t.self, forKey: .attachedAppPID),
            displayID: try c.decodeIfPresent(CGDirectDisplayID.self, forKey: .displayID),
            isStreaming: try c.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false,
            source: try c.decodeIfPresent(FloatingLabelSource.self, forKey: .source) ?? .drawing,
            persistentName: try c.decodeIfPresent(String.self, forKey: .persistentName),
            trackFace: try c.decodeIfPresent(Bool.self, forKey: .trackFace) ?? false,
            faceAnchorID: try c.decodeIfPresent(String.self, forKey: .faceAnchorID)
        )
    }
}

/// Composite semantic identity for `GlassPlatter` reconciliation across canvases and displays.
public struct GlassPlatterSemanticKey: Hashable, Sendable {
    public let id: String
    public let canvasID: String?
    public let displayID: CGDirectDisplayID?

    public init(id: String, canvasID: String? = nil, displayID: CGDirectDisplayID? = nil) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.canvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        self.displayID = self.canvasID == nil ? normalizedDisplayID(displayID) : nil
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

    public var semanticKey: GlassPlatterSemanticKey {
        GlassPlatterSemanticKey(id: id, canvasID: canvasID, displayID: displayID)
    }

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
        self.displayID = normalizedDisplayID(displayID)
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
        guard let raw, let resolved = SkydiveNamedColors.resolve(raw) else {
            return .defaultCyan
        }
        return DrawnShapeColor(
            name: resolved.canonical,
            red: resolved.red,
            green: resolved.green,
            blue: resolved.blue,
            alpha: resolved.alpha
        )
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

public struct DrawnShapeSemanticKey: Hashable, Sendable {
    public let shapeID: String
    public let canvasID: String?
    public let displayID: CGDirectDisplayID?

    public init(shapeID: String, canvasID: String?, displayID: CGDirectDisplayID?) {
        self.shapeID = shapeID
        self.canvasID = canvasID
        self.displayID = normalizedDisplayID(displayID)
    }
}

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
    /// `true` when opted into live 30fps Apple Vision face tracking (`track=face`).
    public var trackFace: Bool
    /// Optional shared face-tracking anchor identifier (defaults to `shapeID` when `trackFace == true`).
    public var faceAnchorID: String?
    public let durationSeconds: Double?
    public let animationDelay: Double
    public let createdAt: Date

    public var resolvedFaceAnchorID: String? {
        guard trackFace else { return nil }
        if let custom = faceAnchorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !custom.isEmpty {
            return custom
        }
        if let sid = shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !sid.isEmpty {
            return sid
        }
        return id.uuidString.lowercased()
    }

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
        displayID: CGDirectDisplayID? = nil,
        trackFace: Bool = false,
        faceAnchorID: String? = nil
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
        self.displayID = normalizedDisplayID(displayID)
        self.trackFace = trackFace
        let trimmedAnchor = faceAnchorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.faceAnchorID = (trimmedAnchor?.isEmpty == false) ? trimmedAnchor : nil
        self.durationSeconds = durationSeconds
        self.animationDelay = max(0.0, animationDelay)
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, color, fillColor, hasStroke, lineWidth, fillOpacity
        case center, radius, rect, startPoint, endPoint, points, startAngle, endAngle
        case closed, smooth, label, group, shapeID, canvasID, attachedAppPID, displayID
        case trackFace, faceAnchorID, durationSeconds, animationDelay, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            kind: try c.decode(DrawnShapeKind.self, forKey: .kind),
            color: try c.decodeIfPresent(DrawnShapeColor.self, forKey: .color) ?? .defaultCyan,
            fillColor: try c.decodeIfPresent(DrawnShapeColor.self, forKey: .fillColor),
            hasStroke: try c.decodeIfPresent(Bool.self, forKey: .hasStroke) ?? true,
            lineWidth: try c.decodeIfPresent(CGFloat.self, forKey: .lineWidth) ?? 4.0,
            fillOpacity: try c.decodeIfPresent(Double.self, forKey: .fillOpacity) ?? 0.10,
            center: try c.decodeIfPresent(CGPoint.self, forKey: .center),
            radius: try c.decodeIfPresent(CGFloat.self, forKey: .radius),
            rect: try c.decodeIfPresent(CGRect.self, forKey: .rect),
            startPoint: try c.decodeIfPresent(CGPoint.self, forKey: .startPoint),
            endPoint: try c.decodeIfPresent(CGPoint.self, forKey: .endPoint),
            points: try c.decodeIfPresent([CGPoint].self, forKey: .points),
            startAngle: try c.decodeIfPresent(Double.self, forKey: .startAngle),
            endAngle: try c.decodeIfPresent(Double.self, forKey: .endAngle),
            closed: try c.decodeIfPresent(Bool.self, forKey: .closed) ?? false,
            smooth: try c.decodeIfPresent(Bool.self, forKey: .smooth) ?? true,
            label: try c.decodeIfPresent(String.self, forKey: .label) ?? "",
            group: try c.decodeIfPresent(String.self, forKey: .group),
            shapeID: try c.decodeIfPresent(String.self, forKey: .shapeID),
            canvasID: try c.decodeIfPresent(String.self, forKey: .canvasID),
            attachedAppPID: try c.decodeIfPresent(pid_t.self, forKey: .attachedAppPID),
            durationSeconds: try c.decodeIfPresent(Double.self, forKey: .durationSeconds),
            animationDelay: try c.decodeIfPresent(Double.self, forKey: .animationDelay) ?? 0.0,
            createdAt: try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(),
            displayID: try c.decodeIfPresent(CGDirectDisplayID.self, forKey: .displayID),
            trackFace: try c.decodeIfPresent(Bool.self, forKey: .trackFace) ?? false,
            faceAnchorID: try c.decodeIfPresent(String.self, forKey: .faceAnchorID)
        )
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
            displayID: displayID,
            trackFace: trackFace,
            faceAnchorID: faceAnchorID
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
            displayID: displayID,
            trackFace: trackFace,
            faceAnchorID: faceAnchorID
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
            displayID: displayID,
            trackFace: trackFace,
            faceAnchorID: faceAnchorID
        )
    }

    /// Stable semantic identity used by unidirectional overlay reconciliation so unchanged shapes
    /// preserve their SwiftUI `UUID` across re-syncs without replaying entrance animations.
    public var semanticKey: DrawnShapeSemanticKey {
        let normalizedShapeID: String = {
            if let sid = shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !sid.isEmpty {
                return sid
            }
            return "uuid:\(id.uuidString.lowercased())"
        }()
        let normalizedCanvasID: String? = {
            guard let cid = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !cid.isEmpty else {
                return nil
            }
            return cid
        }()
        return DrawnShapeSemanticKey(
            shapeID: normalizedShapeID,
            canvasID: normalizedCanvasID,
            displayID: normalizedDisplayID(displayID)
        )
    }

    /// Returns `true` when all rendered geometry, style, attachment, and metadata fields match,
    /// ignoring transient projection identity (`id`), `animationDelay`, and `createdAt`.
    public func hasSameVisualContent(as other: DrawnShape) -> Bool {
        kind == other.kind
            && color == other.color
            && fillColor == other.fillColor
            && hasStroke == other.hasStroke
            && lineWidth == other.lineWidth
            && fillOpacity == other.fillOpacity
            && center == other.center
            && radius == other.radius
            && rect == other.rect
            && startPoint == other.startPoint
            && endPoint == other.endPoint
            && points == other.points
            && startAngle == other.startAngle
            && endAngle == other.endAngle
            && closed == other.closed
            && smooth == other.smooth
            && label == other.label
            && group == other.group
            && shapeID == other.shapeID
            && canvasID == other.canvasID
            && attachedAppPID == other.attachedAppPID
            && displayID == other.displayID
            && trackFace == other.trackFace
            && faceAnchorID == other.faceAnchorID
            && durationSeconds == other.durationSeconds
    }

    /// Produces an updated copy preserving the existing view `id`, `createdAt`, and optional `group`
    /// without re-triggering entrance stagger delay.
    public func updatingInPlace(from existing: DrawnShape) -> DrawnShape {
        DrawnShape(
            id: existing.id,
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
            group: group ?? existing.group,
            shapeID: shapeID,
            canvasID: canvasID,
            attachedAppPID: attachedAppPID,
            durationSeconds: durationSeconds,
            animationDelay: 0.0,
            createdAt: existing.createdAt,
            displayID: displayID,
            trackFace: trackFace,
            faceAnchorID: faceAnchorID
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
        case .pen:
            if let pts = points {
                switch InkPathBuilder.resolvePenGeometry(points: pts, lineWidth: lineWidth) {
                case .empty:
                    return rect ?? .zero
                case .dot(let center, let diameter):
                    let radius = diameter * 0.5
                    return CGRect(
                        x: center.x - radius,
                        y: center.y - radius,
                        width: diameter,
                        height: diameter
                    )
                case .path(let pathPts):
                    guard let first = pathPts.first else { return rect ?? .zero }
                    var minX = first.x
                    var maxX = first.x
                    var minY = first.y
                    var maxY = first.y
                    for pt in pathPts.dropFirst() {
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
            }
            return rect ?? .zero
        case .polyline:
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
        case "amber", "琥珀", "琥珀色":
            return (true, "amber")
        default:
            if let resolved = SkydiveNamedColors.resolve(raw), resolved.alpha > 0.01 {
                return (true, resolved.canonical)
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
            if let resolved = SkydiveNamedColors.resolve(color), resolved.alpha > 0.01 {
                let luma = 0.2126 * resolved.red + 0.7152 * resolved.green + 0.0722 * resolved.blue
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
        default:
            if let resolved = SkydiveNamedColors.resolve(color) {
                return Color(red: resolved.red, green: resolved.green, blue: resolved.blue, opacity: resolved.alpha)
            }
            return Color.white.opacity(0.96)
        }
    }
}
