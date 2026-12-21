import AppKit
import CoreGraphics
import Foundation
import SwiftUI

public enum AgentPhase: String, Sendable {
    case idle
    case listening
    case composing
    case thinking
    case working
    case responding
    case muted
}

public struct PinnedCard: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var body: String
    public var badge: String
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, body: String, badge: String = "INSIGHT", createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.body = body
        self.badge = badge
        self.createdAt = createdAt
    }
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

public enum DrawnShapeKind: String, Codable, CaseIterable, Sendable {
    case circle
    case rect
    case arrow
    case line
    case polyline

    public static func parse(_ raw: String) -> DrawnShapeKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "circle", "oval", "ellipse", "ring", "圆", "圆形":
            return .circle
        case "rect", "rectangle", "box", "square", "矩形", "方框", "正方形":
            return .rect
        case "arrow", "pointer", "箭头":
            return .arrow
        case "line", "segment", "直线", "线段":
            return .line
        case "polyline", "polygon", "path", "curve", "折线", "多边形", "曲线":
            return .polyline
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
        case "pink", "magenta", "rose", "粉", "粉色", "粉红":
            return DrawnShapeColor(name: "pink", red: 1.0, green: 0.28, blue: 0.58)
        case "white", "白", "白色":
            return DrawnShapeColor(name: "white", red: 1.0, green: 1.0, blue: 1.0)
        case "black", "黑", "黑色":
            return DrawnShapeColor(name: "black", red: 0.08, green: 0.08, blue: 0.10)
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

public struct DrawnShape: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let kind: DrawnShapeKind
    public let color: DrawnShapeColor
    public let lineWidth: CGFloat
    public let fillOpacity: Double
    /// Global CoreGraphics top-left screen coordinates.
    public let center: CGPoint?
    public let radius: CGFloat?
    public let rect: CGRect?
    public let startPoint: CGPoint?
    public let endPoint: CGPoint?
    public let points: [CGPoint]?
    public let closed: Bool
    public let smooth: Bool
    public let label: String
    public let durationSeconds: Double?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: DrawnShapeKind,
        color: DrawnShapeColor = .defaultCyan,
        lineWidth: CGFloat = 4.0,
        fillOpacity: Double = 0.10,
        center: CGPoint? = nil,
        radius: CGFloat? = nil,
        rect: CGRect? = nil,
        startPoint: CGPoint? = nil,
        endPoint: CGPoint? = nil,
        points: [CGPoint]? = nil,
        closed: Bool = false,
        smooth: Bool = true,
        label: String = "",
        durationSeconds: Double? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.color = color
        self.lineWidth = lineWidth
        self.fillOpacity = fillOpacity
        self.center = center
        self.radius = radius
        self.rect = rect
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.points = points
        self.closed = closed
        self.smooth = smooth
        self.label = label
        self.durationSeconds = durationSeconds
        self.createdAt = createdAt
    }
}

public enum ShapeCoordinateSpace: String, Sendable {
    case normalized
    case image
    case screen
}

/// Resolves `draw_shape` tool arguments into a CoreGraphics-coordinate `DrawnShape`.
public enum ShapeGeometryResolver {
    public static func resolve(
        args: [String: Any],
        geometry: DisplayGeometry
    ) -> Result<DrawnShape, ShapeResolutionError> {
        guard let rawKind = (args["shape"] as? String) ?? (args["kind"] as? String),
              let kind = DrawnShapeKind.parse(rawKind) else {
            return .failure(.invalidShapeKind((args["shape"] as? String) ?? (args["kind"] as? String) ?? ""))
        }

        let color = DrawnShapeColor.parse(args["color"] as? String)
        let rawLineWidth = number(args["line_width"]) ?? 4.0
        let lineWidth = CGFloat(min(24.0, max(1.0, rawLineWidth)))
        let fillBool = args["fill"] as? Bool
        let rawKindLower = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let closedFlag = (args["closed"] as? Bool)
            ?? (rawKindLower == "polygon" || rawKindLower == "多边形")
        let smoothFlag = (args["smooth"] as? Bool)
            ?? (rawKindLower != "polygon" && rawKindLower != "多边形")
        let defaultFill: Double = (kind == .circle || kind == .rect || (kind == .polyline && closedFlag))
            ? ((fillBool == false) ? 0.0 : 0.10)
            : 0.0
        let rawFillOpacity = number(args["fill_opacity"]) ?? defaultFill
        let fillOpacity = min(0.85, max(0.0, rawFillOpacity))
        let label = ((args["label"] as? String) ?? (args["caption"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = number(args["duration"]).flatMap { $0 > 0 ? min(600.0, $0) : nil }

        let x = number(args["x"]) ?? number(args["center_x"])
        let y = number(args["y"]) ?? number(args["center_y"])
        let radiusArg = number(args["radius"]) ?? number(args["r"])
        let widthArg = number(args["width"]) ?? number(args["w"])
        let heightArg = number(args["height"]) ?? number(args["h"])
        let x1 = number(args["x1"]) ?? number(args["from_x"]) ?? number(args["start_x"])
        let y1 = number(args["y1"]) ?? number(args["from_y"]) ?? number(args["start_y"])
        let x2 = number(args["x2"]) ?? number(args["to_x"]) ?? number(args["end_x"])
        let y2 = number(args["y2"]) ?? number(args["to_y"]) ?? number(args["end_y"])
        let rawPoints = parseRawPoints(args["points"])

        let pointNumeric = rawPoints.flatMap { [$0.x, $0.y] }
        let allNumeric = [x, y, radiusArg, widthArg, heightArg, x1, y1, x2, y2].compactMap { $0 } + pointNumeric
        let space = resolveCoordinateSpace(
            explicit: args["coordinate_space"] as? String,
            values: allNumeric,
            hasImageGeometry: geometry.imageWidth > 0 && geometry.imageHeight > 0
        )

        let screenW = max(1.0, geometry.screenWidth)
        let screenH = max(1.0, geometry.screenHeight)
        let minDim = min(screenW, screenH)
        let scaleX = screenW / Double(max(1, geometry.imageWidth))
        let scaleY = screenH / Double(max(1, geometry.imageHeight))
        let avgScale = (scaleX + scaleY) / 2.0

        func mapPoint(px: Double, py: Double) -> CGPoint {
            switch space {
            case .normalized:
                return CGPoint(
                    x: geometry.originX + px * screenW,
                    y: geometry.originY + py * screenH
                )
            case .image:
                return geometry.toScreen(imgX: px, imgY: py)
            case .screen:
                return CGPoint(x: px, y: py)
            }
        }

        func mapSize(w: Double, h: Double) -> CGSize {
            switch space {
            case .normalized:
                return CGSize(width: w * screenW, height: h * screenH)
            case .image:
                return CGSize(width: w * scaleX, height: h * scaleY)
            case .screen:
                return CGSize(width: w, height: h)
            }
        }

        func mapRadius(_ r: Double) -> CGFloat {
            let raw: Double
            switch space {
            case .normalized:
                raw = r * minDim
            case .image:
                raw = r * avgScale
            case .screen:
                raw = r
            }
            return CGFloat(min(minDim * 0.48, max(8.0, raw)))
        }

        let anchorFrac = positionAnchor(args["position"] as? String)
        let defaultCenter = CGPoint(
            x: geometry.originX + anchorFrac.x * screenW,
            y: geometry.originY + anchorFrac.y * screenH
        )

        switch kind {
        case .circle:
            let center: CGPoint
            if let cx = x, let cy = y {
                center = mapPoint(px: cx, py: cy)
            } else {
                center = defaultCenter
            }
            let radius: CGFloat
            if let r = radiusArg {
                radius = mapRadius(r)
            } else if let w = widthArg {
                radius = mapRadius(w / 2.0)
            } else {
                radius = CGFloat(minDim * 0.16)
            }
            let bounds = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2.0,
                height: radius * 2.0
            )
            return .success(DrawnShape(
                kind: .circle,
                color: color,
                lineWidth: lineWidth,
                fillOpacity: fillOpacity,
                center: center,
                radius: radius,
                rect: bounds,
                label: label,
                durationSeconds: duration
            ))

        case .rect:
            let rect: CGRect
            if let sx1 = x1, let sy1 = y1, let sx2 = x2, let sy2 = y2 {
                let p1 = mapPoint(px: sx1, py: sy1)
                let p2 = mapPoint(px: sx2, py: sy2)
                rect = CGRect(
                    x: min(p1.x, p2.x),
                    y: min(p1.y, p2.y),
                    width: max(12.0, abs(p2.x - p1.x)),
                    height: max(12.0, abs(p2.y - p1.y))
                )
            } else {
                let size: CGSize
                if let w = widthArg, let h = heightArg {
                    let mapped = mapSize(w: w, h: h)
                    size = CGSize(width: max(12.0, mapped.width), height: max(12.0, mapped.height))
                } else {
                    size = CGSize(width: screenW * 0.30, height: screenH * 0.24)
                }

                if let cx = number(args["center_x"]), let cy = number(args["center_y"]) {
                    let c = mapPoint(px: cx, py: cy)
                    rect = CGRect(x: c.x - size.width / 2.0, y: c.y - size.height / 2.0, width: size.width, height: size.height)
                } else if let rx = number(args["x"]), let ry = number(args["y"]) {
                    let origin = mapPoint(px: rx, py: ry)
                    rect = CGRect(origin: origin, size: size)
                } else {
                    rect = CGRect(
                        x: defaultCenter.x - size.width / 2.0,
                        y: defaultCenter.y - size.height / 2.0,
                        width: size.width,
                        height: size.height
                    )
                }
            }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return .success(DrawnShape(
                kind: .rect,
                color: color,
                lineWidth: lineWidth,
                fillOpacity: fillOpacity,
                center: center,
                rect: rect,
                label: label,
                durationSeconds: duration
            ))

        case .line, .arrow:
            let start: CGPoint
            let end: CGPoint
            if let sx1 = x1, let sy1 = y1, let sx2 = x2, let sy2 = y2 {
                start = mapPoint(px: sx1, py: sy1)
                end = mapPoint(px: sx2, py: sy2)
            } else {
                start = CGPoint(x: defaultCenter.x - screenW * 0.14, y: defaultCenter.y)
                end = CGPoint(x: defaultCenter.x + screenW * 0.14, y: defaultCenter.y)
            }
            let bounds = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: max(2.0, abs(end.x - start.x)),
                height: max(2.0, abs(end.y - start.y))
            )
            let mid = CGPoint(x: (start.x + end.x) / 2.0, y: (start.y + end.y) / 2.0)
            return .success(DrawnShape(
                kind: kind,
                color: color,
                lineWidth: lineWidth,
                fillOpacity: 0.0,
                center: mid,
                rect: bounds,
                startPoint: start,
                endPoint: end,
                label: label,
                durationSeconds: duration
            ))

        case .polyline:
            guard rawPoints.count >= 2 else {
                return .failure(.invalidPolylinePoints)
            }
            let mapped = rawPoints.map { mapPoint(px: $0.x, py: $0.y) }
            let xs = mapped.map(\.x)
            let ys = mapped.map(\.y)
            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 0
            let bounds = CGRect(
                x: minX,
                y: minY,
                width: max(2.0, maxX - minX),
                height: max(2.0, maxY - minY)
            )
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            return .success(DrawnShape(
                kind: .polyline,
                color: color,
                lineWidth: lineWidth,
                fillOpacity: closedFlag ? fillOpacity : 0.0,
                center: center,
                rect: bounds,
                startPoint: mapped.first,
                endPoint: mapped.last,
                points: mapped,
                closed: closedFlag,
                smooth: smoothFlag,
                label: label,
                durationSeconds: duration
            ))
        }
    }

    /// Parses polyline points from either a JSON array (`[[x, y], ...]` / `[{"x": ..., "y": ...}]`)
    /// or compact Wire string syntax (`"x1,y1;x2,y2;x3,y3"`).
    private static func parseRawPoints(_ raw: Any?) -> [(x: Double, y: Double)] {
        if let str = raw as? String {
            return str
                .split(whereSeparator: { $0 == ";" || $0 == "|" })
                .compactMap { seg -> (x: Double, y: Double)? in
                    let cleaned = seg.trimmingCharacters(in: CharacterSet(charactersIn: "()[] \t\n\r"))
                    let parts = cleaned.split(separator: ",")
                    guard parts.count == 2,
                          let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                          let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                          x.isFinite, y.isFinite else {
                        return nil
                    }
                    return (x, y)
                }
        }
        if let arr = raw as? [Any] {
            return arr.compactMap { item -> (x: Double, y: Double)? in
                if let pair = item as? [Any], pair.count >= 2,
                   let x = number(pair[0]), let y = number(pair[1]),
                   x.isFinite, y.isFinite {
                    return (x, y)
                }
                if let dict = item as? [String: Any],
                   let x = number(dict["x"]), let y = number(dict["y"]),
                   x.isFinite, y.isFinite {
                    return (x, y)
                }
                return nil
            }
        }
        return []
    }

    private static func resolveCoordinateSpace(
        explicit: String?,
        values: [Double],
        hasImageGeometry: Bool
    ) -> ShapeCoordinateSpace {
        if let raw = explicit?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch raw {
            case "normalized", "fraction", "relative":
                return .normalized
            case "screen", "cg", "points":
                return .screen
            case "image", "pixel", "pixels":
                return .image
            default:
                break
            }
        }
        if values.isEmpty {
            return .normalized
        }
        if values.allSatisfy({ $0 >= 0.0 && $0 <= 1.0 }) {
            return .normalized
        }
        return hasImageGeometry ? .image : .screen
    }

    private static func positionAnchor(_ raw: String?) -> CGPoint {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "top-left", "top_left", "topleft", "左上":
            return CGPoint(x: 0.25, y: 0.25)
        case "top-right", "top_right", "topright", "右上":
            return CGPoint(x: 0.75, y: 0.25)
        case "bottom-left", "bottom_left", "bottomleft", "左下":
            return CGPoint(x: 0.25, y: 0.75)
        case "bottom-right", "bottom_right", "bottomright", "右下":
            return CGPoint(x: 0.75, y: 0.75)
        case "top", "top-center", "顶部":
            return CGPoint(x: 0.5, y: 0.25)
        case "bottom", "bottom-center", "底部":
            return CGPoint(x: 0.5, y: 0.75)
        case "left", "左侧":
            return CGPoint(x: 0.25, y: 0.5)
        case "right", "右侧":
            return CGPoint(x: 0.75, y: 0.5)
        default:
            return CGPoint(x: 0.5, y: 0.5)
        }
    }

    private static func number(_ raw: Any?) -> Double? {
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

public enum ShapeResolutionError: LocalizedError, Equatable {
    case invalidShapeKind(String)
    case invalidPolylinePoints

    public var errorDescription: String? {
        switch self {
        case .invalidShapeKind(let raw):
            return "不支持的图形类型：\(raw.isEmpty ? "(empty)" : raw)，请使用 circle / rect / arrow / line / polyline"
        case .invalidPolylinePoints:
            return "polyline 至少需要 2 个坐标点（如 points=\"0.4,0.5;0.5,0.35;0.6,0.5\"）"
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

/// Central observable UI & session state shared by all native panels in a single process.
@MainActor
public final class AppState: ObservableObject {
    @Published public var phase: AgentPhase = .idle
    @Published public var isExpanded: Bool = true
    @Published public var isTextComposing: Bool = false
    @Published public var isVoiceActive: Bool = false
    @Published public var isMuted: Bool = false
    @Published public var isDemoMode: Bool = false

    @Published public var voiceHotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    @Published public var statusText: String = "就绪 · \(EnvConfig.shared.voiceHotkeyDisplayLabel) 唤醒"
    @Published public var backendLabel: String = "Voice Live"
    @Published public var composerText: String = ""
    @Published public var liveTranscript: String = ""
    @Published public var lastUserPrompt: String = ""
    @Published public var streamingAnswer: String = ""
    @Published public var showAnswerPlatter: Bool = false
    @Published public var lastError: String? = nil

    // 60Hz Metal shader uniforms driven by AVAudioEngine/vDSP
    @Published public var audioRMS: Float = 0.0
    @Published public var audioPeak: Float = 0.0
    /// Incremented whenever the user submits a prompt or voice turn, triggering the luminous border ink wave.
    @Published public var submitInkTrigger: UInt64 = 0

    // Desktop Canvas overlays
    @Published public var pinnedCards: [PinnedCard] = []
    @Published public var highlights: [ScreenHighlight] = []
    @Published public var clickRipples: [ClickRipple] = []
    @Published public var drawnShapes: [DrawnShape] = []

    private var shapeExpiryTasks: [UUID: Task<Void, Never>] = [:]

    // Independent Agent Cursor overlay
    @Published public var agentCursorVisible: Bool = false
    @Published public var agentCursorTarget: CGPoint = CGPoint(x: 640, y: 400)
    @Published public var agentActionLabel: String? = nil

    // Notes & Permissions
    @Published public var notes: [ConversationNote] = []
    @Published public var permissions: PermissionStatus = Permissions.current()

    // Explicit task state machine UI mirror
    @Published public var activeTask: TaskRecord? = nil
    @Published public var queuedTasks: [TaskRecord] = []
    @Published public var waitingInputTasks: [TaskRecord] = []
    @Published public var taskStatusSummary: String = ""

    // Auto-recording & replay report state
    @Published public var isRecording: Bool = false
    @Published public var activeSessionDir: String? = nil
    @Published public var lastSessionReportURL: URL? = nil

    // Action callbacks wired by AppController
    public var onToggleVoice: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onSubmitText: ((String) -> Void)?
    public var onFocusText: (() -> Void)?
    public var onReleaseFocus: (() -> Void)?
    public var onDismissOverlay: (() -> Void)?
    public var onOpenNotes: (() -> Void)?
    public var onOpenPermissions: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init() {}

    public func refreshPermissions() {
        permissions = Permissions.current()
    }

    public func pinCard(title: String, body: String, badge: String = "INSIGHT") {
        let card = PinnedCard(title: title, body: body, badge: badge)
        if pinnedCards.count >= 4 {
            pinnedCards.removeFirst()
        }
        pinnedCards.append(card)
    }

    public func removeCard(id: UUID) {
        pinnedCards.removeAll { $0.id == id }
    }

    public func clearCards() {
        pinnedCards.removeAll()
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
        let ripple = ClickRipple(screenPoint: point)
        clickRipples.append(ripple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.clickRipples.removeAll { $0.id == ripple.id }
        }
    }

    public static let maxDrawnShapes = 64

    public func addShape(_ shape: DrawnShape) {
        if drawnShapes.count >= Self.maxDrawnShapes {
            let removed = drawnShapes.removeFirst()
            shapeExpiryTasks[removed.id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: removed.id)
        }
        drawnShapes.append(shape)

        if let duration = shape.durationSeconds, duration > 0 {
            let shapeID = shape.id
            let ns = UInt64(duration * 1_000_000_000)
            shapeExpiryTasks[shapeID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled else { return }
                self?.removeShape(id: shapeID)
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

    public func clearShapes() {
        for task in shapeExpiryTasks.values {
            task.cancel()
        }
        shapeExpiryTasks.removeAll()
        drawnShapes.removeAll()
    }

    /// Resets transient canvas overlays, cards, drawn shapes, and answer state between automated eval cases.
    public func resetCanvasAndTransientUI() {
        clearShapes()
        clearHighlights()
        clearCards()
        clickRipples.removeAll()
        agentCursorVisible = false
        agentActionLabel = nil
        showAnswerPlatter = false
        streamingAnswer = ""
        lastUserPrompt = ""
        liveTranscript = ""
        composerText = ""
        lastError = nil
        isTextComposing = false
        phase = .idle
        statusText = "就绪 · \(voiceHotkeyLabel) 唤醒"
        activeTask = nil
        queuedTasks = []
        waitingInputTasks = []
        taskStatusSummary = ""
    }

    /// Synchronizes the explicit task state machine snapshot into observable UI state
    /// without mutating pill frame geometry.
    public func syncTaskSnapshot(_ snapshot: TaskQueueSnapshot, resumedTask: TaskRecord? = nil) {
        activeTask = snapshot.activeTask
        queuedTasks = snapshot.queuedTasks
        waitingInputTasks = snapshot.waitingInputTasks

        var parts: [String] = []
        if let resumed = resumedTask {
            parts.append("恢复 #\(resumed.id) \(Self.shortTaskLabel(resumed.title))")
        } else if let active = snapshot.activeTask {
            parts.append("#\(active.id) \(Self.shortTaskLabel(active.title))")
        }
        if !snapshot.waitingInputTasks.isEmpty {
            if let first = snapshot.waitingInputTasks.first, snapshot.waitingInputTasks.count == 1 {
                parts.append("待补全 #\(first.id) \(Self.shortTaskLabel(first.title))")
            } else {
                parts.append("待补全 \(snapshot.waitingInputTasks.count)")
            }
        }
        if !snapshot.queuedTasks.isEmpty {
            parts.append("排队 \(snapshot.queuedTasks.count)")
        }
        taskStatusSummary = parts.joined(separator: " · ")
    }

    private static func shortTaskLabel(_ title: String, maxChars: Int = 18) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxChars { return trimmed }
        return String(trimmed.prefix(maxChars - 1)) + "…"
    }

    public func appendNote(user: String, assistant: String) {
        let entry = ConversationNote(userPrompt: user, assistantReply: assistant)
        notes.insert(entry, at: 0)
        if notes.count > 80 {
            notes.removeLast(notes.count - 80)
        }
    }

    public func triggerSubmittedInk() {
        submitInkTrigger &+= 1
    }

    /// Hydrates `notes` from persisted `TaskRecord`s (newest first) on startup so history survives app restarts.
    public func hydrateNotes(from tasks: [TaskRecord], limit: Int = 80) {
        let hydrated: [ConversationNote] = tasks
            .filter { !$0.hidden }
            .compactMap { task in
                let prompt = task.request.trimmingCharacters(in: .whitespacesAndNewlines)
                let reply = (task.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty || !reply.isEmpty else { return nil }
                let ts = task.deactivated ?? task.changed
                return ConversationNote(
                    timestamp: Date(timeIntervalSince1970: ts),
                    userPrompt: prompt,
                    assistantReply: reply
                )
            }
            .prefix(max(0, limit))
            .map { $0 }
        if !hydrated.isEmpty {
            notes = hydrated
        }
    }

    public func dismissAnswerPlatter() {
        showAnswerPlatter = false
        streamingAnswer = ""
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
            showAnswerPlatter = false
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
            lastUserPrompt = "帮我整理今天下午的会议并重点标出需要准备材料的那场"
            streamingAnswer = "已为你扫描今日日历与待办事项：\n1. **14:00 架构评审会**（需提前 10 分钟打开设计文档）\n2. **16:30 Copilot Skydive 原生版验收**（重点演示 Liquid Glass + 120fps Metal 着色器）\n已将核心日程固定到右侧卡片，并在屏幕上标注了关键入口。"
            showAnswerPlatter = true
            pinnedCards = [
                PinnedCard(
                    title: "今日关键日程",
                    body: "• 14:00 架构评审会 (Teams)\n• 16:30 原生 Swift 版验收\n• 18:00 合并发布分支",
                    badge: "SCHEDULE"
                ),
                PinnedCard(
                    title: "准备清单",
                    body: "✓ 120fps Metal 液态球着色器\n✓ 原生 Liquid Glass 玻璃胶囊\n→ 实机截图对比验收",
                    badge: "ACTION"
                )
            ]
            highlights = [
                ScreenHighlight(
                    screenRect: CGRect(x: screen.width * 0.14, y: screen.height * 0.28, width: 290, height: 110),
                    caption: "关键会议入口 · 14:00 架构评审"
                )
            ]
            agentCursorVisible = true
            agentCursorTarget = CGPoint(x: screen.width * 0.14 + 145, y: screen.height * 0.28 + 55)
            agentActionLabel = "查看会议详情"
            triggerClickRipple(at: agentCursorTarget)
            triggerSubmittedInk()
        }
    }
}
