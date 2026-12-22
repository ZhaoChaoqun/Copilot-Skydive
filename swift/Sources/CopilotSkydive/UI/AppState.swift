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

/// Persistent high-contrast floating pill label rendered inside `InkOverlayPanel`,
/// optionally anchored above a live person's head via 30fps Apple Vision face tracking (`trackFace == true`).
public struct FloatingLabel: Identifiable, Equatable, Codable, Sendable {
    public static let defaultFontSize: CGFloat = 18.0
    public static let minFontSize: CGFloat = 12.0
    public static let maxFontSize: CGFloat = 64.0

    public let id: String
    public var text: String
    /// Normalized `[0, 1]` screen coordinates (top-left origin).
    public var x: Double
    public var y: Double
    public var color: String?
    public var fontSize: CGFloat
    public var trackFace: Bool
    public var hasLockedFace: Bool

    public init(
        id: String,
        text: String,
        x: Double,
        y: Double,
        color: String? = nil,
        fontSize: CGFloat = FloatingLabel.defaultFontSize,
        trackFace: Bool = false,
        hasLockedFace: Bool = false
    ) {
        self.id = id
        self.text = text
        self.x = min(0.98, max(0.02, x))
        self.y = min(0.96, max(0.02, y))
        self.color = color
        self.fontSize = CGFloat(min(Double(Self.maxFontSize), max(Double(Self.minFontSize), Double(fontSize))))
        self.trackFace = trackFace
        self.hasLockedFace = hasLockedFace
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

public typealias ScreenShape = DrawnShape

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
    public var group: String?
    public var shapeID: String?
    public let durationSeconds: Double?
    public let animationDelay: Double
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
        group: String? = nil,
        shapeID: String? = nil,
        durationSeconds: Double? = nil,
        animationDelay: Double = 0.0,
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
        let trimmedGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = (trimmedGroup?.isEmpty == false) ? trimmedGroup : nil
        let trimmedShapeID = shapeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.shapeID = (trimmedShapeID?.isEmpty == false) ? trimmedShapeID : nil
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

    public func withID(_ newID: UUID, animationDelay: Double? = nil) -> DrawnShape {
        DrawnShape(
            id: newID,
            kind: kind,
            color: color,
            lineWidth: lineWidth,
            fillOpacity: fillOpacity,
            center: center,
            radius: radius,
            rect: rect,
            startPoint: startPoint,
            endPoint: endPoint,
            points: points,
            closed: closed,
            smooth: smooth,
            label: label,
            group: group,
            shapeID: shapeID,
            durationSeconds: durationSeconds,
            animationDelay: animationDelay ?? self.animationDelay,
            createdAt: createdAt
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

/// Transient visual marquee state rendered around a shape group during `scale_shapes` / `move_shapes`.
public struct ShapeTransformMarquee: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let oldBounds: CGRect
    public let newBounds: CGRect
    public let factor: CGFloat
    /// When non-nil, only shapes whose `id` is in this set animate with the transform; `nil` applies to all shapes.
    public let targetShapeIDs: Set<UUID>?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        oldBounds: CGRect,
        newBounds: CGRect,
        factor: CGFloat,
        targetShapeIDs: Set<UUID>? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.oldBounds = oldBounds
        self.newBounds = newBounds
        self.factor = factor
        self.targetShapeIDs = targetShapeIDs
        self.createdAt = createdAt
    }
}

/// Output of a pure group-scaling transformation over drawn canvas shapes.
public struct ShapeScaleResult: Equatable, Sendable {
    public let shapes: [DrawnShape]
    public let oldBounds: CGRect
    public let newBounds: CGRect
    public let requestedFactor: Double
    public let appliedFactor: CGFloat

    public init(
        shapes: [DrawnShape],
        oldBounds: CGRect,
        newBounds: CGRect,
        requestedFactor: Double,
        appliedFactor: CGFloat
    ) {
        self.shapes = shapes
        self.oldBounds = oldBounds
        self.newBounds = newBounds
        self.requestedFactor = requestedFactor
        self.appliedFactor = appliedFactor
    }
}

/// Scales and optionally translates all currently drawn canvas shapes uniformly around their combined center,
/// clamping geometry cleanly within `[0.02, 0.98]` of the active display bounds.
public enum ShapeGroupScaler {
    public static let minFactor: Double = 0.25
    public static let maxFactor: Double = 4.0
    public static let safeInsetFraction: Double = 0.02

    public static func scale(
        shapes: [DrawnShape],
        factor rawFactor: Double,
        dx: Double = 0.0,
        dy: Double = 0.0,
        geometry: DisplayGeometry
    ) -> ShapeScaleResult? {
        guard !shapes.isEmpty else { return nil }
        let clampedFactor = min(maxFactor, max(minFactor, rawFactor))

        var oldBounds = shapes[0].screenBounds
        for shape in shapes.dropFirst() {
            oldBounds = oldBounds.union(shape.screenBounds)
        }

        let screenW = max(1.0, geometry.screenWidth)
        let screenH = max(1.0, geometry.screenHeight)
        let safeMinX = geometry.originX + safeInsetFraction * screenW
        let safeMaxX = geometry.originX + (1.0 - safeInsetFraction) * screenW
        let safeMinY = geometry.originY + safeInsetFraction * screenH
        let safeMaxY = geometry.originY + (1.0 - safeInsetFraction) * screenH
        let safeWidth = max(16.0, safeMaxX - safeMinX)
        let safeHeight = max(16.0, safeMaxY - safeMinY)

        // Cap effective scale so the scaled group still fits inside the safe screen box without squashing proportions.
        // Preserve exact 1.0 factor for pure translations so existing geometry/lineWidth never distort.
        let isPureTranslation = abs(clampedFactor - 1.0) < 1e-9
        var effectiveFactor = clampedFactor
        if !isPureTranslation {
            if oldBounds.width > 1.0 && Double(oldBounds.width) * effectiveFactor > safeWidth {
                effectiveFactor = min(effectiveFactor, safeWidth / Double(oldBounds.width))
            }
            if oldBounds.height > 1.0 && Double(oldBounds.height) * effectiveFactor > safeHeight {
                effectiveFactor = min(effectiveFactor, safeHeight / Double(oldBounds.height))
            }
            effectiveFactor = max(minFactor, effectiveFactor)
        }

        let rawShiftX = abs(dx) <= 1.5 ? dx * screenW : dx
        let rawShiftY = abs(dy) <= 1.5 ? dy * screenH : dy

        let oldCenter = CGPoint(x: oldBounds.midX, y: oldBounds.midY)
        let scaledHalfW = Double(oldBounds.width) * effectiveFactor * 0.5
        let scaledHalfH = Double(oldBounds.height) * effectiveFactor * 0.5
        let targetCenterX = min(
            max(Double(oldCenter.x) + rawShiftX, safeMinX + scaledHalfW),
            safeMaxX - scaledHalfW
        )
        let targetCenterY = min(
            max(Double(oldCenter.y) + rawShiftY, safeMinY + scaledHalfH),
            safeMaxY - scaledHalfH
        )
        let targetCenter = CGPoint(x: targetCenterX, y: targetCenterY)
        let f = CGFloat(effectiveFactor)

        func transformPoint(_ pt: CGPoint) -> CGPoint {
            let nx = Double(targetCenter.x + (pt.x - oldCenter.x) * f)
            let ny = Double(targetCenter.y + (pt.y - oldCenter.y) * f)
            return CGPoint(
                x: min(safeMaxX, max(safeMinX, nx)),
                y: min(safeMaxY, max(safeMinY, ny))
            )
        }

        let lineWidthScale: CGFloat = isPureTranslation ? 1.0 : CGFloat(min(1.8, max(0.65, sqrt(effectiveFactor))))
        let scaledShapes: [DrawnShape] = shapes.map { shape in
            let newLineWidth = isPureTranslation ? shape.lineWidth : min(24.0, max(1.5, shape.lineWidth * lineWidthScale))
            switch shape.kind {
            case .circle:
                let origCenter = shape.center ?? CGPoint(x: shape.screenBounds.midX, y: shape.screenBounds.midY)
                let origRadius = shape.radius ?? (shape.screenBounds.width * 0.5)
                let proposedRadius = max(6.0, origRadius * f)
                let maxSafeRadius = CGFloat(min(safeWidth, safeHeight) * 0.5)
                let newRadius = isPureTranslation ? origRadius : min(maxSafeRadius, proposedRadius)
                let rawCenter = CGPoint(
                    x: targetCenter.x + (origCenter.x - oldCenter.x) * f,
                    y: targetCenter.y + (origCenter.y - oldCenter.y) * f
                )
                let clampedCenter = CGPoint(
                    x: min(safeMaxX - Double(newRadius), max(safeMinX + Double(newRadius), Double(rawCenter.x))),
                    y: min(safeMaxY - Double(newRadius), max(safeMinY + Double(newRadius), Double(rawCenter.y)))
                )
                let bounds = CGRect(
                    x: clampedCenter.x - newRadius,
                    y: clampedCenter.y - newRadius,
                    width: newRadius * 2.0,
                    height: newRadius * 2.0
                )
                return DrawnShape(
                    id: shape.id,
                    kind: .circle,
                    color: shape.color,
                    lineWidth: newLineWidth,
                    fillOpacity: shape.fillOpacity,
                    center: clampedCenter,
                    radius: newRadius,
                    rect: bounds,
                    label: shape.label,
                    group: shape.group,
                    shapeID: shape.shapeID,
                    durationSeconds: shape.durationSeconds,
                    animationDelay: 0.0,
                    createdAt: shape.createdAt
                )

            case .rect:
                let r = shape.rect ?? shape.screenBounds
                let p1 = transformPoint(CGPoint(x: r.minX, y: r.minY))
                let p2 = transformPoint(CGPoint(x: r.maxX, y: r.maxY))
                let newRect = CGRect(
                    x: min(p1.x, p2.x),
                    y: min(p1.y, p2.y),
                    width: max(8.0, abs(p2.x - p1.x)),
                    height: max(8.0, abs(p2.y - p1.y))
                )
                return DrawnShape(
                    id: shape.id,
                    kind: .rect,
                    color: shape.color,
                    lineWidth: newLineWidth,
                    fillOpacity: shape.fillOpacity,
                    center: CGPoint(x: newRect.midX, y: newRect.midY),
                    rect: newRect,
                    label: shape.label,
                    group: shape.group,
                    shapeID: shape.shapeID,
                    durationSeconds: shape.durationSeconds,
                    animationDelay: 0.0,
                    createdAt: shape.createdAt
                )

            case .line, .arrow:
                let s = transformPoint(shape.startPoint ?? shape.screenBounds.origin)
                let e = transformPoint(shape.endPoint ?? CGPoint(x: shape.screenBounds.maxX, y: shape.screenBounds.maxY))
                let bounds = CGRect(
                    x: min(s.x, e.x),
                    y: min(s.y, e.y),
                    width: max(2.0, abs(e.x - s.x)),
                    height: max(2.0, abs(e.y - s.y))
                )
                return DrawnShape(
                    id: shape.id,
                    kind: shape.kind,
                    color: shape.color,
                    lineWidth: newLineWidth,
                    fillOpacity: shape.fillOpacity,
                    center: CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5),
                    rect: bounds,
                    startPoint: s,
                    endPoint: e,
                    label: shape.label,
                    group: shape.group,
                    shapeID: shape.shapeID,
                    durationSeconds: shape.durationSeconds,
                    animationDelay: 0.0,
                    createdAt: shape.createdAt
                )

            case .polyline:
                let transformed = (shape.points ?? []).map(transformPoint)
                let first = transformed.first ?? targetCenter
                var minX = first.x
                var maxX = first.x
                var minY = first.y
                var maxY = first.y
                for pt in transformed.dropFirst() {
                    minX = min(minX, pt.x)
                    maxX = max(maxX, pt.x)
                    minY = min(minY, pt.y)
                    maxY = max(maxY, pt.y)
                }
                let bounds = CGRect(
                    x: minX,
                    y: minY,
                    width: max(2.0, maxX - minX),
                    height: max(2.0, maxY - minY)
                )
                return DrawnShape(
                    id: shape.id,
                    kind: .polyline,
                    color: shape.color,
                    lineWidth: newLineWidth,
                    fillOpacity: shape.fillOpacity,
                    center: CGPoint(x: bounds.midX, y: bounds.midY),
                    rect: bounds,
                    points: transformed,
                    closed: shape.closed,
                    smooth: shape.smooth,
                    label: shape.label,
                    group: shape.group,
                    shapeID: shape.shapeID,
                    durationSeconds: shape.durationSeconds,
                    animationDelay: 0.0,
                    createdAt: shape.createdAt
                )
            }
        }

        var newBounds = scaledShapes[0].screenBounds
        for shape in scaledShapes.dropFirst() {
            newBounds = newBounds.union(shape.screenBounds)
        }

        return ShapeScaleResult(
            shapes: scaledShapes,
            oldBounds: oldBounds,
            newBounds: newBounds,
            requestedFactor: clampedFactor,
            appliedFactor: f
        )
    }
}

/// Pure style resolver for the floating answer pill (`say` style flags and `style_answer` command).
public enum AnswerStyleResolver {
    public static let defaultFontSize: CGFloat = 15.0
    public static let minFontSize: CGFloat = 12.0
    public static let maxFontSize: CGFloat = 72.0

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
        case "pink", "magenta", "rose", "粉", "粉色", "粉红":
            return (true, "pink")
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
        case "pink":   return Color(red: 1.00, green: 0.42, blue: 0.68)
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

public enum ShapeCoordinateSpace: String, Sendable {
    case normalized
    case image
    case screen
}

/// Resolves `draw_shape` tool arguments into a CoreGraphics-coordinate `DrawnShape`
/// delegating display-space projection to `DisplayCoordinateSpace` (`CoordinateResolver`).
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
        let lineWidth = CGFloat(min(24.0, max(1.0, number(args["line_width"]) ?? 4.0)))
        let rawKindLower = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let closedFlag = (args["closed"] as? Bool) ?? (rawKindLower == "polygon" || rawKindLower == "多边形")
        let smoothFlag = (args["smooth"] as? Bool) ?? (rawKindLower != "polygon" && rawKindLower != "多边形")
        let defaultFill: Double = (kind == .circle || kind == .rect || (kind == .polyline && closedFlag))
            ? (((args["fill"] as? Bool) == false) ? 0.0 : 0.10)
            : 0.0
        let fillOpacity = min(0.85, max(0.0, number(args["fill_opacity"]) ?? defaultFill))
        let label = ((args["label"] as? String) ?? (args["caption"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let groupArg = (args["group"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = (groupArg?.isEmpty == false) ? groupArg : nil
        let shapeIDArg = ((args["shape_id"] as? String) ?? (args["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shapeID = (shapeIDArg?.isEmpty == false) ? shapeIDArg : nil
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

        let allNumeric = [x, y, radiusArg, widthArg, heightArg, x1, y1, x2, y2].compactMap { $0 }
            + rawPoints.flatMap { [$0.x, $0.y] }
        let coordSpace = DisplayCoordinateSpace(geometry: geometry)
        let space = resolveCoordinateSpace(
            explicit: args["coordinate_space"] as? String,
            values: allNumeric,
            hasImageGeometry: geometry.imageWidth > 0 && geometry.imageHeight > 0
        )

        let screenW = max(1.0, geometry.screenWidth)
        let screenH = max(1.0, geometry.screenHeight)
        let minDim = min(screenW, screenH)

        func mapPoint(_ px: Double, _ py: Double) -> CGPoint {
            switch space {
            case .normalized:
                return CoordinateResolver.resolve(CoordinateSpec(x: .normalized(px), y: .normalized(py)), in: coordSpace)
            case .image:
                return CoordinateResolver.resolve(CoordinateSpec(x: .pixel(px), y: .pixel(py)), in: coordSpace)
            case .screen:
                return CGPoint(x: px, y: py)
            }
        }

        func mapSize(_ w: Double, _ h: Double) -> CGSize {
            switch space {
            case .normalized: return CGSize(width: w * screenW, height: h * screenH)
            case .image: return CGSize(width: w * coordSpace.scaleX, height: h * coordSpace.scaleY)
            case .screen: return CGSize(width: w, height: h)
            }
        }

        func mapRadius(_ r: Double) -> CGFloat {
            let raw: Double = switch space {
            case .normalized: r * minDim
            case .image: r * ((coordSpace.scaleX + coordSpace.scaleY) * 0.5)
            case .screen: r
            }
            return CGFloat(min(minDim * 0.48, max(8.0, raw)))
        }

        let anchor = positionAnchor(args["position"] as? String)
        let defaultCenter = CoordinateResolver.resolve(CoordinateSpec(x: .normalized(anchor.x), y: .normalized(anchor.y)), in: coordSpace)

        switch kind {
        case .circle:
            let center = (x != nil && y != nil) ? mapPoint(x!, y!) : defaultCenter
            let radius = radiusArg.map(mapRadius) ?? widthArg.map { mapRadius($0 * 0.5) } ?? CGFloat(minDim * 0.16)
            let bounds = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2.0, height: radius * 2.0)
            return .success(DrawnShape(
                kind: .circle, color: color, lineWidth: lineWidth, fillOpacity: fillOpacity,
                center: center, radius: radius, rect: bounds, label: label,
                group: group, shapeID: shapeID, durationSeconds: duration
            ))

        case .rect:
            let rect: CGRect
            if let sx1 = x1, let sy1 = y1, let sx2 = x2, let sy2 = y2 {
                let p1 = mapPoint(sx1, sy1)
                let p2 = mapPoint(sx2, sy2)
                rect = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: max(12.0, abs(p2.x - p1.x)), height: max(12.0, abs(p2.y - p1.y)))
            } else {
                let rawSize = (widthArg != nil && heightArg != nil) ? mapSize(widthArg!, heightArg!) : CGSize(width: screenW * 0.30, height: screenH * 0.24)
                let size = CGSize(width: max(12.0, rawSize.width), height: max(12.0, rawSize.height))
                if let cx = number(args["center_x"]), let cy = number(args["center_y"]) {
                    let c = mapPoint(cx, cy)
                    rect = CGRect(x: c.x - size.width * 0.5, y: c.y - size.height * 0.5, width: size.width, height: size.height)
                } else if let rx = number(args["x"]), let ry = number(args["y"]) {
                    rect = CGRect(origin: mapPoint(rx, ry), size: size)
                } else {
                    rect = CGRect(x: defaultCenter.x - size.width * 0.5, y: defaultCenter.y - size.height * 0.5, width: size.width, height: size.height)
                }
            }
            return .success(DrawnShape(
                kind: .rect, color: color, lineWidth: lineWidth, fillOpacity: fillOpacity,
                center: CGPoint(x: rect.midX, y: rect.midY), rect: rect, label: label,
                group: group, shapeID: shapeID, durationSeconds: duration
            ))

        case .line, .arrow:
            let start = (x1 != nil && y1 != nil && x2 != nil && y2 != nil) ? mapPoint(x1!, y1!) : CGPoint(x: defaultCenter.x - screenW * 0.14, y: defaultCenter.y)
            let end = (x1 != nil && y1 != nil && x2 != nil && y2 != nil) ? mapPoint(x2!, y2!) : CGPoint(x: defaultCenter.x + screenW * 0.14, y: defaultCenter.y)
            let bounds = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: max(2.0, abs(end.x - start.x)), height: max(2.0, abs(end.y - start.y)))
            return .success(DrawnShape(
                kind: kind, color: color, lineWidth: lineWidth, fillOpacity: 0.0,
                center: CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5),
                rect: bounds, startPoint: start, endPoint: end, label: label,
                group: group, shapeID: shapeID, durationSeconds: duration
            ))

        case .polyline:
            guard rawPoints.count >= 2 else { return .failure(.invalidPolylinePoints) }
            let mapped = rawPoints.map { mapPoint($0.x, $0.y) }
            let xs = mapped.map(\.x), ys = mapped.map(\.y)
            let bounds = CGRect(
                x: xs.min() ?? 0, y: ys.min() ?? 0,
                width: max(2.0, (xs.max() ?? 0) - (xs.min() ?? 0)),
                height: max(2.0, (ys.max() ?? 0) - (ys.min() ?? 0))
            )
            return .success(DrawnShape(
                kind: .polyline, color: color, lineWidth: lineWidth, fillOpacity: closedFlag ? fillOpacity : 0.0,
                center: CGPoint(x: bounds.midX, y: bounds.midY), rect: bounds,
                startPoint: mapped.first, endPoint: mapped.last, points: mapped,
                closed: closedFlag, smooth: smoothFlag, label: label,
                group: group, shapeID: shapeID, durationSeconds: duration
            ))
        }
    }

    private static func parseRawPoints(_ raw: Any?) -> [(x: Double, y: Double)] {
        if let str = raw as? String {
            return str.split(whereSeparator: { $0 == ";" || $0 == "|" }).compactMap { seg in
                let parts = seg.trimmingCharacters(in: CharacterSet(charactersIn: "()[] \t\n\r")).split(separator: ",")
                guard parts.count == 2,
                      let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                      let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                      x.isFinite, y.isFinite else { return nil }
                return (x, y)
            }
        }
        if let arr = raw as? [Any] {
            return arr.compactMap { item in
                if let pair = item as? [Any], pair.count >= 2, let x = number(pair[0]), let y = number(pair[1]), x.isFinite, y.isFinite {
                    return (x, y)
                }
                if let dict = item as? [String: Any], let x = number(dict["x"]), let y = number(dict["y"]), x.isFinite, y.isFinite {
                    return (x, y)
                }
                return nil
            }
        }
        return []
    }

    private static func resolveCoordinateSpace(explicit: String?, values: [Double], hasImageGeometry: Bool) -> ShapeCoordinateSpace {
        switch explicit?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "normalized", "fraction", "relative": return .normalized
        case "screen", "cg", "points": return .screen
        case "image", "pixel", "pixels": return .image
        default: break
        }
        if values.isEmpty || values.allSatisfy({ $0 >= 0.0 && $0 <= 1.0 }) { return .normalized }
        return hasImageGeometry ? .image : .screen
    }

    private static func positionAnchor(_ raw: String?) -> CGPoint {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "top-left", "top_left", "topleft", "左上": return CGPoint(x: 0.25, y: 0.25)
        case "top-right", "top_right", "topright", "右上": return CGPoint(x: 0.75, y: 0.25)
        case "bottom-left", "bottom_left", "bottomleft", "左下": return CGPoint(x: 0.25, y: 0.75)
        case "bottom-right", "bottom_right", "bottomright", "右下": return CGPoint(x: 0.75, y: 0.75)
        case "top", "top-center", "顶部": return CGPoint(x: 0.5, y: 0.25)
        case "bottom", "bottom-center", "底部": return CGPoint(x: 0.5, y: 0.75)
        case "left", "左侧": return CGPoint(x: 0.25, y: 0.5)
        case "right", "右侧": return CGPoint(x: 0.75, y: 0.5)
        default: return CGPoint(x: 0.5, y: 0.5)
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
    @Published public var isStreamingAnswer: Bool = false
    @Published public var showAnswerPlatter: Bool = false
    @Published public var answerFontSize: CGFloat = AnswerStyleResolver.defaultFontSize
    @Published public var answerTextColor: String? = nil
    @Published public var answerBold: Bool = false
    @Published public var lastError: String? = nil

    // 60Hz Metal shader uniforms driven by AVAudioEngine/vDSP
    @Published public var audioRMS: Float = 0.0
    @Published public var audioPeak: Float = 0.0

    // Desktop Canvas overlays
    @Published public var pinnedCards: [PinnedCard] = []
    @Published public var highlights: [ScreenHighlight] = []
    @Published public var clickRipples: [ClickRipple] = []
    @Published public var drawnShapes: [DrawnShape] = []
    @Published public var floatingLabels: [FloatingLabel] = []
    @Published public var activeShapeMarquee: ShapeTransformMarquee? = nil

    public var onFaceTrackingStateChanged: ((Bool) -> Void)?

    private var shapeExpiryTasks: [UUID: Task<Void, Never>] = [:]
    private var shapeStaggerScheduler = ShapeStaggerScheduler()
    private var marqueeDismissTask: Task<Void, Never>? = nil

    // Independent Agent Cursor overlay
    @Published public var agentCursorVisible: Bool = false
    @Published public var agentCursorTarget: CGPoint = CGPoint(x: 640, y: 400)
    @Published public var agentCursorClickPulse: UInt64 = 0
    @Published public var agentActionLabel: String? = nil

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
        agentCursorClickPulse &+= 1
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

    private static func fallbackDisplayGeometry() -> DisplayGeometry {
        let cgBounds = CGDisplayBounds(CGMainDisplayID())
        let bounds = (cgBounds.width > 0 && cgBounds.height > 0)
            ? cgBounds
            : CGRect(origin: .zero, size: defaultLabelReferenceSize)
        return DisplayGeometry(
            displayID: CGMainDisplayID(),
            originX: Double(bounds.origin.x),
            originY: Double(bounds.origin.y),
            screenWidth: Double(bounds.width),
            screenHeight: Double(bounds.height),
            imageWidth: Int(bounds.width),
            imageHeight: Int(bounds.height)
        )
    }

    private func matchingShapeIndices(for groupOrID: String?) -> [Int] {
        guard let raw = groupOrID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return Array(drawnShapes.indices)
        }
        return drawnShapes.indices.filter { drawnShapes[$0].matchesIdentifier(raw) }
    }

    /// Translates shapes matching `group` (or `shapeID`), or all shapes when `group == nil`,
    /// animating only the affected subset and returning the number of moved shapes.
    @discardableResult
    public func moveShapes(
        dx: CGFloat,
        dy: CGFloat,
        group: String? = nil,
        displayGeometry: DisplayGeometry? = nil
    ) -> Int {
        guard let result = scaleShapes(
            factor: 1.0,
            dx: Double(dx),
            dy: Double(dy),
            group: group,
            displayGeometry: displayGeometry
        ) else {
            return 0
        }
        return result.shapes.count
    }

    @discardableResult
    public func scaleShapes(
        factor: Double,
        dx: Double = 0.0,
        dy: Double = 0.0,
        group: String? = nil,
        displayGeometry: DisplayGeometry? = nil
    ) -> ShapeScaleResult? {
        let indices = matchingShapeIndices(for: group)
        guard !indices.isEmpty else { return nil }
        let targetShapes = indices.map { drawnShapes[$0] }
        let geometry = displayGeometry ?? Self.fallbackDisplayGeometry()
        guard let result = ShapeGroupScaler.scale(
            shapes: targetShapes,
            factor: factor,
            dx: dx,
            dy: dy,
            geometry: geometry
        ) else {
            return nil
        }

        var updated = drawnShapes
        for (offset, shapeIdx) in indices.enumerated() {
            updated[shapeIdx] = result.shapes[offset]
        }
        drawnShapes = updated

        let affectedIDs = Set(result.shapes.map(\.id))
        let marquee = ShapeTransformMarquee(
            oldBounds: result.oldBounds,
            newBounds: result.newBounds,
            factor: result.appliedFactor,
            targetShapeIDs: affectedIDs
        )
        activeShapeMarquee = marquee
        marqueeDismissTask?.cancel()
        let marqueeID = marquee.id
        marqueeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            if self?.activeShapeMarquee?.id == marqueeID {
                self?.activeShapeMarquee = nil
            }
        }
        return result
    }

    public static let maxFloatingLabels = 32

    @discardableResult
    public func upsertFloatingLabel(
        id rawID: String,
        text: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        color: String? = nil,
        size: String? = nil,
        trackFace: Bool? = nil,
        referenceSize: CGSize? = nil
    ) -> FloatingLabel? {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return nil }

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
        let parsedSize: CGFloat? = size.flatMap { AnswerStyleResolver.parseFontSize($0) }.map {
            CGFloat(min(Double(FloatingLabel.maxFontSize), max(Double(FloatingLabel.minFontSize), Double($0))))
        }

        if let idx = floatingLabels.firstIndex(where: { $0.id == normalizedID }) {
            var existing = floatingLabels[idx]
            if let text {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { existing.text = trimmed }
            }
            if let normalizedX {
                existing.x = normalizedX
                existing.hasLockedFace = false
            }
            if let normalizedY {
                existing.y = normalizedY
                existing.hasLockedFace = false
            }
            if parsedColor.recognized {
                existing.color = parsedColor.canonical
            }
            if let parsedSize {
                existing.fontSize = parsedSize
            }
            if let trackFace {
                existing.trackFace = trackFace
                if !trackFace { existing.hasLockedFace = false }
            }
            floatingLabels[idx] = existing
            notifyFaceTrackingStateChanged()
            return existing
        }

        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedText = trimmedText.isEmpty ? rawID.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedText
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
            fontSize: parsedSize ?? FloatingLabel.defaultFontSize,
            trackFace: trackFace ?? false
        )
        floatingLabels.append(created)
        notifyFaceTrackingStateChanged()
        return created
    }

    @discardableResult
    public func removeFloatingLabel(id rawID: String) -> Bool {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        let before = floatingLabels.count
        floatingLabels.removeAll { $0.id == normalizedID }
        if floatingLabels.count != before {
            notifyFaceTrackingStateChanged()
            return true
        }
        return false
    }

    public func clearFloatingLabels() {
        guard !floatingLabels.isEmpty else { return }
        floatingLabels.removeAll()
        notifyFaceTrackingStateChanged()
    }

    public func applyFaceTrackedPositions(_ updates: [String: (x: Double, y: Double)]) {
        guard !updates.isEmpty else { return }
        var changed = false
        var updated = floatingLabels
        for i in updated.indices {
            guard updated[i].trackFace, let pos = updates[updated[i].id] else { continue }
            if abs(updated[i].x - pos.x) > 0.0005 || abs(updated[i].y - pos.y) > 0.0005 || !updated[i].hasLockedFace {
                updated[i].x = pos.x
                updated[i].y = pos.y
                updated[i].hasLockedFace = true
                changed = true
            }
        }
        if changed {
            floatingLabels = updated
        }
    }

    private func notifyFaceTrackingStateChanged() {
        let hasFaceTracked = floatingLabels.contains(where: \.trackFace)
        onFaceTrackingStateChanged?(hasFaceTracked)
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
                marqueeDismissTask?.cancel()
                marqueeDismissTask = nil
                activeShapeMarquee = nil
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
        marqueeDismissTask?.cancel()
        marqueeDismissTask = nil
        activeShapeMarquee = nil
        drawnShapes.removeAll()
    }

    public func clearShapes() {
        clearShapesOnly()
        clearFloatingLabels()
    }

    /// Resets transient canvas overlays, cards, drawn shapes, labels, and answer state between automated eval cases.
    public func resetCanvasAndTransientUI() {
        clearShapes()
        clearFloatingLabels()
        clearHighlights()
        clearCards()
        clickRipples.removeAll()
        agentCursorVisible = false
        agentActionLabel = nil
        showAnswerPlatter = false
        streamingAnswer = ""
        resetAnswerStyle()
        lastUserPrompt = ""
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

    public func resetAnswerStyle() {
        answerFontSize = AnswerStyleResolver.defaultFontSize
        answerTextColor = nil
        answerBold = false
    }

    public func applyAnswerStyle(
        text: String? = nil,
        color: String? = nil,
        size: String? = nil,
        scale: Double? = nil,
        bold: Bool? = nil,
        reset: Bool = false
    ) {
        if reset {
            resetAnswerStyle()
        }
        if let color {
            let parsed = AnswerStyleResolver.normalizeColor(color)
            if parsed.recognized {
                answerTextColor = parsed.canonical
            }
        }
        if let size, let parsedSize = AnswerStyleResolver.parseFontSize(size) {
            answerFontSize = parsedSize
        } else if let scale {
            answerFontSize = AnswerStyleResolver.scaledFontSize(current: answerFontSize, factor: scale)
        }
        if let bold {
            answerBold = bold
        }
        if let text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                streamingAnswer = trimmed
                showAnswerPlatter = true
            }
        } else if !streamingAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            showAnswerPlatter = true
        } else {
            showAnswerPlatter = false
        }
    }

    public func dismissAnswerPlatter() {
        showAnswerPlatter = false
        isStreamingAnswer = false
        streamingAnswer = ""
        resetAnswerStyle()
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
        }
    }
}
