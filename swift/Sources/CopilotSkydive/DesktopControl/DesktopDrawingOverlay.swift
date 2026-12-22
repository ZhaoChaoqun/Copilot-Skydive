import CoreGraphics
import Foundation

/// Registry and coordinator for desktop vector/glass drawings (`DesktopDrawingOverlay`),
/// enforcing unique IDs (`[a-z0-9_-]`), picture-bounds validation, and click-to-dismiss semantics.
public final class DesktopDrawingOverlay: @unchecked Sendable {
    public enum Target: Equatable, Hashable, Sendable {
        case desktop
        case canvas(String)
    }

    public struct Panel: Equatable, Sendable {
        public let target: Target
        public var frame: CGRect
        public var isVisible: Bool

        public init(target: Target, frame: CGRect, isVisible: Bool = true) {
            self.target = target
            self.frame = frame
            self.isVisible = isVisible
        }
    }

    public typealias Drawing = DesktopDrawing

    private let lock = NSLock()
    private var nodesByTarget: [Target: [DesktopDrawingNode]] = [:]
    private var nextAutoID: Int = 1
    private var zCounter: Int = 1
    public var pictureSize: CGSize

    public init(pictureSize: CGSize = CGSize(width: 1512, height: 982)) {
        self.pictureSize = pictureSize
    }

    public func allDrawings(for target: Target = .desktop) -> [DesktopDrawing] {
        lock.withLock { (nodesByTarget[target] ?? []).map(\.drawing) }
    }

    public func allTargetsAndDrawings() -> [Target: [DesktopDrawing]] {
        lock.withLock {
            var out: [Target: [DesktopDrawing]] = [:]
            for (k, v) in nodesByTarget {
                out[k] = v.map(\.drawing)
            }
            return out
        }
    }

    public func totalCount() -> Int {
        lock.withLock { nodesByTarget.values.reduce(0) { $0 + $1.count } }
    }

    /// Validates ID charset `[a-z0-9_-]` and global uniqueness across desktop & all canvases.
    public func validateID(_ rawID: String?, target: Target) throws -> String {
        guard let rawID, !rawID.isEmpty else {
            return lock.withLock {
                let id = "d\(nextAutoID)"
                nextAutoID += 1
                return id
            }
        }
        let lower = rawID.lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")
        guard lower.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw DesktopControlError.invalidCommandArgument("Drawing ID must match [a-z0-9_-].")
        }
        let conflict: DesktopControlError? = lock.withLock {
            for (existingTarget, list) in nodesByTarget {
                if list.contains(where: { $0.drawing.id == lower }) {
                    if existingTarget != target {
                        if existingTarget == .desktop || target == .desktop {
                            return .ambiguousDrawingIDDesktopAndCanvas(lower)
                        }
                        return .ambiguousDrawingIDAcrossCanvases(lower)
                    }
                    // Same target: allow in-place update or unique conflict?
                    // Original Skydive replaces/rejects duplicates; reject duplicate across targets, replace on same target.
                }
            }
            return nil
        }
        if let conflict {
            throw conflict
        }
        return lower
    }

    /// Applies any of the 10 vector/glass drawing commands (`box`, `rect`, `fill`, `line`, `circle`, `arc`, `polyline`, `platter`, `label`, `annotations.clear`).
    @discardableResult
    public func apply(
        command: SkydiveAppEvent.Command,
        target: Target = .desktop,
        validateInstalledFont: (String) -> Bool = DrawingLabelLayer.isInstalledFont
    ) throws -> String {
        if command.kind == .annotationsClear {
            clearAll()
            return "Cleared all annotations."
        }

        let resolvedTarget: Target = {
            if let cid = command.placement?.canvasID, !cid.isEmpty {
                return .canvas(cid.lowercased())
            }
            return target
        }()
        let drawingID = try validateID(command.placement?.id, target: resolvedTarget)
        let style = command.style ?? SkydiveAppEvent.Style()
        let canvasName: String? = {
            if case .canvas(let id) = resolvedTarget { return id }
            return nil
        }()

        let drawing: DesktopDrawing
        switch command.kind {
        case .box, .rect, .fill:
            let p1: SkydiveAppEvent.Point
            let p2: SkydiveAppEvent.Point
            if let pl = command.placement, let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                p1 = SkydiveAppEvent.Point(x: x1, y: y1)
                p2 = SkydiveAppEvent.Point(x: x2, y: y2)
            } else if let a = command.point, let b = command.secondaryPoint {
                p1 = a
                p2 = b
            } else {
                throw DesktopControlError.drawingSyntax(kind: command.kind.rawValue)
            }
            try validatePointInPicture(p1)
            try validatePointInPicture(p2)
            let x1 = min(p1.x, p2.x), x2 = max(p1.x, p2.x)
            let y1 = min(p1.y, p2.y), y2 = max(p1.y, p2.y)
            guard (x2 - x1) > 0, (y2 - y1) > 0 else {
                throw DesktopControlError.drawingSyntax(kind: command.kind.rawValue)
            }
            let kind: DesktopDrawing.Kind = {
                switch command.kind {
                case .box: return .box
                case .rect: return .rect
                default: return .fill
                }
            }()
            drawing = DesktopDrawing(
                id: drawingID,
                kind: kind,
                targetCanvasID: canvasName,
                rect: CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1),
                strokeColor: style.strokeColor ?? style.color,
                fillColor: kind == .fill ? (style.fillColor ?? style.color) : style.fillColor,
                lineWidth: CGFloat(style.width ?? 3.0)
            )

        case .line:
            let p1: SkydiveAppEvent.Point
            let p2: SkydiveAppEvent.Point
            if let pl = command.placement, let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                p1 = SkydiveAppEvent.Point(x: x1, y: y1)
                p2 = SkydiveAppEvent.Point(x: x2, y: y2)
            } else if let a = command.point, let b = command.secondaryPoint {
                p1 = a
                p2 = b
            } else {
                throw DesktopControlError.drawingSyntax(kind: "line")
            }
            try validatePointInPicture(p1)
            try validatePointInPicture(p2)
            guard abs(p1.x - p2.x) > 0.001 || abs(p1.y - p2.y) > 0.001 else {
                throw DesktopControlError.drawingSyntax(kind: "line")
            }
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .line,
                targetCanvasID: canvasName,
                startPoint: CGPoint(x: p1.x, y: p1.y),
                endPoint: CGPoint(x: p2.x, y: p2.y),
                strokeColor: style.strokeColor ?? style.color,
                lineWidth: CGFloat(style.width ?? 3.0)
            )

        case .circle:
            let c: SkydiveAppEvent.Point
            if let pl = command.placement, let cx = pl.centerX, let cy = pl.centerY {
                c = SkydiveAppEvent.Point(x: cx, y: cy)
            } else if let pt = command.point {
                c = pt
            } else {
                throw DesktopControlError.drawingSyntax(kind: "circle")
            }
            guard let r = command.placement?.radius, r.isFinite, r > 0 else {
                throw DesktopControlError.drawingSyntax(kind: "circle")
            }
            try validatePointInPicture(c)
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .circle,
                targetCanvasID: canvasName,
                center: CGPoint(x: c.x, y: c.y),
                radius: CGFloat(r),
                strokeColor: style.strokeColor ?? style.color,
                fillColor: style.fillColor,
                lineWidth: CGFloat(style.width ?? 3.0)
            )

        case .arc:
            let c: SkydiveAppEvent.Point
            if let pl = command.placement, let cx = pl.centerX, let cy = pl.centerY {
                c = SkydiveAppEvent.Point(x: cx, y: cy)
            } else if let pt = command.point {
                c = pt
            } else {
                throw DesktopControlError.drawingSyntax(kind: "arc")
            }
            guard let pl = command.placement,
                  let r = pl.radius, r.isFinite, r > 0,
                  let s = pl.startAngle, s.isFinite,
                  let e = pl.endAngle, e.isFinite else {
                throw DesktopControlError.drawingSyntax(kind: "arc")
            }
            try validatePointInPicture(c)
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .arc,
                targetCanvasID: canvasName,
                center: CGPoint(x: c.x, y: c.y),
                radius: CGFloat(r),
                startAngle: s,
                endAngle: e,
                strokeColor: style.strokeColor ?? style.color,
                lineWidth: CGFloat(style.width ?? 3.0)
            )

        case .polyline:
            let pts = command.points ?? []
            guard pts.count >= 2 else { throw DesktopControlError.drawingSyntax(kind: "polyline") }
            for p in pts { try validatePointInPicture(p) }
            let distinct = Set(pts.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" })
            guard distinct.count >= 2 else { throw DesktopControlError.drawingSyntax(kind: "polyline") }
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .polyline,
                targetCanvasID: canvasName,
                points: pts.map { CGPoint(x: $0.x, y: $0.y) },
                strokeColor: style.strokeColor ?? style.color,
                lineWidth: CGFloat(style.width ?? 3.0)
            )

        case .platter:
            let p1: SkydiveAppEvent.Point
            let p2: SkydiveAppEvent.Point
            if let pl = command.placement, let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                p1 = SkydiveAppEvent.Point(x: x1, y: y1)
                p2 = SkydiveAppEvent.Point(x: x2, y: y2)
            } else if let a = command.point, let b = command.secondaryPoint {
                p1 = a
                p2 = b
            } else {
                throw DesktopControlError.drawingSyntax(kind: "platter")
            }
            try validatePointInPicture(p1)
            try validatePointInPicture(p2)
            let x1 = min(p1.x, p2.x), x2 = max(p1.x, p2.x)
            let y1 = min(p1.y, p2.y), y2 = max(p1.y, p2.y)
            guard (x2 - x1) > 0, (y2 - y1) > 0 else {
                throw DesktopControlError.drawingSyntax(kind: "platter")
            }
            let rad = style.cornerRadius ?? 14.0
            guard rad.isFinite, rad >= 0 else { throw DesktopControlError.drawingSyntax(kind: "platter") }
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .platter,
                targetCanvasID: canvasName,
                rect: CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1),
                tintColor: style.tintColor ?? style.color,
                cornerRadius: CGFloat(rad)
            )

        case .label:
            guard let pos = command.point else { throw DesktopControlError.drawingSyntax(kind: "label") }
            try validatePointInPicture(pos)
            guard let text = command.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DesktopControlError.drawingSyntax(kind: "label")
            }
            if let fontName = style.fontName, !validateInstalledFont(fontName) {
                throw DesktopControlError.invalidFontName
            }
            let fontSize: CGFloat
            let styleName = style.textStyle?.rawValue
            if let styleName, let spec = DrawingLabelLayer.spec(for: styleName) {
                fontSize = spec.points
            } else {
                fontSize = CGFloat(style.fontSize ?? 17.0)
            }
            let ts = DesktopDrawingTextStyle(
                styleName: styleName,
                fontSize: fontSize,
                fontName: style.fontName,
                emphasized: style.emphasized,
                colorName: style.color
            )
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .label,
                targetCanvasID: canvasName,
                rect: CGRect(x: pos.x, y: pos.y, width: max(60, CGFloat(text.count) * fontSize * 0.6), height: fontSize * 1.4),
                text: text,
                textStyle: ts
            )

        default:
            throw DesktopControlError.unknownDrawingCommand
        }

        lock.withLock {
            let node = DesktopDrawingNode(drawing: drawing, zIndex: zCounter, createdAtMonotonic: ProcessInfo.processInfo.systemUptime)
            zCounter += 1
            var list = nodesByTarget[resolvedTarget, default: []]
            list.removeAll { $0.drawing.id == drawing.id }
            list.append(node)
            nodesByTarget[resolvedTarget] = list
        }
        return "Drew \(drawing.kind.rawValue) (id=\(drawing.id))."
    }

    /// Plain left-click hit test: dismisses the topmost matching annotation and returns `true` (so caller reports `"Dismissed annotation."`).
    @discardableResult
    public func dismissAnnotationAt(point: CGPoint, target: Target = .desktop) -> Bool {
        lock.withLock {
            guard var list = nodesByTarget[target], !list.isEmpty else { return false }
            for idx in stride(from: list.count - 1, through: 0, by: -1) {
                let bounds = list[idx].drawing.boundingRect.insetBy(dx: -8, dy: -8)
                if bounds.contains(point) {
                    list.remove(at: idx)
                    nodesByTarget[target] = list
                    return true
                }
            }
            return false
        }
    }

    public func clearAll(target: Target? = nil) {
        lock.withLock {
            if let target {
                nodesByTarget[target] = []
            } else {
                nodesByTarget.removeAll()
            }
        }
    }

    public func obstacles(for target: Target = .desktop) -> [AnnotationObstacle] {
        allDrawings(for: target).map { AnnotationObstacle(id: $0.id, rect: $0.boundingRect) }
    }

    private func validatePointInPicture(_ pt: SkydiveAppEvent.Point) throws {
        guard pt.x.isFinite, pt.y.isFinite,
              pt.x >= 0, pt.y >= 0,
              pt.x <= Double(pictureSize.width),
              pt.y <= Double(pictureSize.height) else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
    }
}
