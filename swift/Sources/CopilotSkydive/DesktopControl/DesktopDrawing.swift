import CoreGraphics
import Foundation

/// Canonical vector & glass drawing model aligned with original ChatGPT Skydive (`DesktopDrawing`).
public struct DesktopDrawing: Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case box
        case rect
        case fill
        case line
        case circle
        case arc
        case polyline
        case platter
        case label
    }

    public let id: String
    public let kind: Kind
    public var targetCanvasID: String?
    public var rect: CGRect?
    public var startPoint: CGPoint?
    public var endPoint: CGPoint?
    public var center: CGPoint?
    public var radius: CGFloat?
    public var startAngle: Double?
    public var endAngle: Double?
    public var points: [CGPoint]
    public var strokeColor: String?
    public var fillColor: String?
    public var tintColor: String?
    public var lineWidth: CGFloat
    public var cornerRadius: CGFloat
    public var text: String?
    public var textStyle: DesktopDrawingTextStyle?
    public var trackFace: Bool
    public var ownerPID: pid_t?

    public init(
        id: String,
        kind: Kind,
        targetCanvasID: String? = nil,
        rect: CGRect? = nil,
        startPoint: CGPoint? = nil,
        endPoint: CGPoint? = nil,
        center: CGPoint? = nil,
        radius: CGFloat? = nil,
        startAngle: Double? = nil,
        endAngle: Double? = nil,
        points: [CGPoint] = [],
        strokeColor: String? = nil,
        fillColor: String? = nil,
        tintColor: String? = nil,
        lineWidth: CGFloat = 3.0,
        cornerRadius: CGFloat = 14.0,
        text: String? = nil,
        textStyle: DesktopDrawingTextStyle? = nil,
        trackFace: Bool = false,
        ownerPID: pid_t? = nil
    ) {
        self.id = id
        self.kind = kind
        self.targetCanvasID = targetCanvasID
        self.rect = rect
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.center = center
        self.radius = radius
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.points = points
        self.strokeColor = strokeColor
        self.fillColor = fillColor
        self.tintColor = tintColor
        self.lineWidth = lineWidth
        self.cornerRadius = cornerRadius
        self.text = text
        self.textStyle = textStyle
        self.trackFace = trackFace
        self.ownerPID = (ownerPID ?? 0) > 0 ? ownerPID : nil
    }

    /// Bounding rectangle in picture / display coordinates for hit-testing and obstacle avoidance.
    public var boundingRect: CGRect {
        if let rect { return rect }
        if let c = center, let r = radius {
            return CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        }
        if let s = startPoint, let e = endPoint {
            return CGRect(
                x: min(s.x, e.x),
                y: min(s.y, e.y),
                width: max(4, abs(e.x - s.x)),
                height: max(4, abs(e.y - s.y))
            )
        }
        if !points.isEmpty {
            let xs = points.map(\.x)
            let ys = points.map(\.y)
            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 0
            return CGRect(x: minX, y: minY, width: max(4, maxX - minX), height: max(4, maxY - minY))
        }
        return .zero
    }
}

/// Tree node representing a layered drawing item (`DesktopDrawingNode`).
public struct DesktopDrawingNode: Equatable, Identifiable, Sendable {
    public var id: String { drawing.id }
    public var drawing: DesktopDrawing
    public var zIndex: Int
    public var createdAtMonotonic: Double

    public init(drawing: DesktopDrawing, zIndex: Int = 0, createdAtMonotonic: Double = 0) {
        self.drawing = drawing
        self.zIndex = zIndex
        self.createdAtMonotonic = createdAtMonotonic
    }
}

/// Typography styling attached to `label` commands (`DesktopDrawingTextStyle`).
public struct DesktopDrawingTextStyle: Equatable, Sendable {
    public let styleName: String?
    public let fontSize: CGFloat
    public let fontName: String?
    public let emphasized: Bool
    public let colorName: String?
    public let hasExplicitPixelSize: Bool

    public init(
        styleName: String? = nil,
        fontSize: CGFloat = 17.0,
        fontName: String? = nil,
        emphasized: Bool = false,
        colorName: String? = nil,
        hasExplicitPixelSize: Bool = false
    ) {
        self.styleName = styleName
        self.fontSize = fontSize
        self.fontName = fontName
        self.emphasized = emphasized
        self.colorName = colorName
        self.hasExplicitPixelSize = hasExplicitPixelSize
    }
}

/// Obstacle rect used to keep Composer / floating labels from overlapping critical annotations (`AnnotationObstacle`).
public struct AnnotationObstacle: Equatable, Sendable {
    public let id: String
    public let rect: CGRect
    public let padding: CGFloat

    public init(id: String, rect: CGRect, padding: CGFloat = 8.0) {
        self.id = id
        self.rect = rect
        self.padding = padding
    }

    public var expandedRect: CGRect {
        rect.insetBy(dx: -padding, dy: -padding)
    }
}
