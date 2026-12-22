import CoreGraphics
import Foundation

/// Ink stroke, text, background, platter, selection, and close-panel domain models aligned with original Skydive (`InkTracking`).
public struct InkStroke: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let tool: InkTool
    public var points: [CGPoint]
    public let color: String?
    public let lineWidth: CGFloat

    public init(id: UUID = UUID(), tool: InkTool, points: [CGPoint], color: String? = nil, lineWidth: CGFloat = 4.0) {
        self.id = id
        self.tool = tool
        self.points = points
        self.color = color
        self.lineWidth = lineWidth
    }

    public var boundingRect: CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: max(4, maxX - minX), height: max(4, maxY - minY))
    }
}

public struct InkBackground: Equatable, Sendable {
    public var isOn: Bool
    public var color: String?

    public init(isOn: Bool = false, color: String? = nil) {
        self.isOn = isOn
        self.color = color
    }
}

public struct InkText: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var anchor: CGPoint
    public var text: String
    public var color: String?
    public var fontSize: CGFloat?

    public init(
        id: UUID = UUID(),
        anchor: CGPoint,
        text: String,
        color: String? = nil,
        fontSize: CGFloat? = nil
    ) {
        self.id = id
        self.anchor = anchor
        self.text = text
        self.color = color
        self.fontSize = fontSize
    }
}

public struct InkPlatter: Equatable, Sendable {
    public var frame: CGRect
    public var isVisible: Bool

    public init(frame: CGRect = .zero, isVisible: Bool = false) {
        self.frame = frame
        self.isVisible = isVisible
    }
}

public struct InkPlatterCursor: Equatable, Sendable {
    public var position: CGPoint
    public var activeTool: InkTool?

    public init(position: CGPoint = .zero, activeTool: InkTool? = nil) {
        self.position = position
        self.activeTool = activeTool
    }
}

public struct InkSelectionEdit: Equatable, Sendable {
    public var selectedStrokeIDs: Set<UUID>
    public var clipboardStrokes: [InkStroke]
    public var selectionRect: CGRect?

    public init(
        selectedStrokeIDs: Set<UUID> = [],
        clipboardStrokes: [InkStroke] = [],
        selectionRect: CGRect? = nil
    ) {
        self.selectedStrokeIDs = selectedStrokeIDs
        self.clipboardStrokes = clipboardStrokes
        self.selectionRect = selectionRect
    }
}

public struct InkClosePanel: Equatable, Sendable {
    public var isVisible: Bool
    public var anchorPoint: CGPoint

    public init(isVisible: Bool = false, anchorPoint: CGPoint = .zero) {
        self.isVisible = isVisible
        self.anchorPoint = anchorPoint
    }
}

public struct InkWindow: Equatable, Sendable {
    public var frame: CGRect
    public var isVisible: Bool

    public init(frame: CGRect = .zero, isVisible: Bool = false) {
        self.frame = frame
        self.isVisible = isVisible
    }
}

/// Complete 11-tool stateful Ink engine (`InkLayer`) supporting `pen`, `pen2..pen7`, `bg`, `eraser`, `selection`, `text1`
/// and enforcing all 18 original Skydive ink validation diagnostics.
public final class InkLayer: @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var strokes: [InkStroke] = []
    public private(set) var texts: [InkText] = []
    public private(set) var background: InkBackground = InkBackground()
    public private(set) var selection: InkSelectionEdit = InkSelectionEdit()
    public private(set) var cursor: InkPlatterCursor = InkPlatterCursor()

    private var activeStroke: InkStroke?
    private var activeToolDown: InkTool?
    private var bgPositionedPoint: CGPoint?
    private var selectionStartPoint: CGPoint?
    public var pictureSize: CGSize

    public init(pictureSize: CGSize = CGSize(width: 1512, height: 982)) {
        self.pictureSize = pictureSize
    }

    public func reset() {
        lock.withLock {
            strokes.removeAll()
            texts.removeAll()
            background = InkBackground()
            selection = InkSelectionEdit()
            activeStroke = nil
            activeToolDown = nil
            bgPositionedPoint = nil
            selectionStartPoint = nil
        }
    }

    public func execute(_ cmd: InkCommand) throws -> String {
        if let speed = cmd.speed {
            _ = try InkPlayback.validateSpeed(speed)
        }
        return try lock.withLock {
            switch cmd.tool {
            case .bg:
                return try handleBackground(cmd)
            case .text1:
                return try handleText1(cmd)
            case .selection:
                return try handleSelection(cmd)
            case .eraser:
                return try handleEraser(cmd)
            case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7:
                return try handlePen(cmd)
            }
        }
    }

    private func handleBackground(_ cmd: InkCommand) throws -> String {
        switch cmd.gesture {
        case .on:
            background = InkBackground(isOn: true, color: cmd.color)
            return "Ink background turned on\(cmd.color.map { " (\($0))" } ?? "")."
        case .off:
            guard cmd.color == nil, cmd.points.isEmpty else {
                throw DesktopControlError.bgOffTakesNoArguments
            }
            background = InkBackground(isOn: false, color: nil)
            return "Ink background turned off."
        case .move:
            guard cmd.color == nil, cmd.size == nil, let pt = cmd.points.first else {
                throw DesktopControlError.invalidBgMove
            }
            let cg = try validatePoint(pt)
            bgPositionedPoint = cg
            cursor = InkPlatterCursor(position: cg, activeTool: .bg)
            return "Ink bg moved to (\(Int(cg.x)),\(Int(cg.y)))."
        case .down:
            guard let start = bgPositionedPoint ?? (cmd.points.first.flatMap { try? validatePoint($0) }) else {
                throw DesktopControlError.positionBgBeforeDown
            }
            activeToolDown = .bg
            activeStroke = InkStroke(tool: .bg, points: [start], color: cmd.color, lineWidth: CGFloat(cmd.size ?? 18.0))
            return "Ink bg down at (\(Int(start.x)),\(Int(start.y)))."
        case .up:
            guard cmd.points.isEmpty else {
                throw DesktopControlError.bgUpTakesNoArguments
            }
            if activeToolDown == .bg, let stroke = activeStroke {
                strokes.append(stroke)
                activeStroke = nil
                activeToolDown = nil
            }
            cursor.activeTool = nil
            return "Ink bg lifted."
        default:
            throw DesktopControlError.invalidBgAction
        }
    }

    private func handleText1(_ cmd: InkCommand) throws -> String {
        guard let txt = cmd.text, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopControlError.invalidText1Syntax
        }
        guard cmd.points.count <= 1 else {
            throw DesktopControlError.oneStartingPointPerLabel
        }
        let anchor: CGPoint
        if let pt = cmd.points.first {
            anchor = try validatePoint(pt)
        } else {
            anchor = CGPoint(x: pictureSize.width * 0.5, y: pictureSize.height * 0.85)
        }
        let entry = InkText(
            anchor: anchor,
            text: txt,
            color: cmd.color,
            fontSize: cmd.size.map { CGFloat($0) }
        )
        texts.append(entry)
        return "Rendered text1: \(txt)"
    }

    private func handlePen(_ cmd: InkCommand) throws -> String {
        switch cmd.gesture {
        case .stroke:
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard let first = cmd.points.first, first.isAbsolute else {
                throw DesktopControlError.startWithAbsolutePoint
            }
            let cgPoints = try cmd.points.map { try validatePoint($0) }
            let width = CGFloat(cmd.size ?? Double(penWidth(for: cmd.tool)))
            let stroke = InkStroke(tool: cmd.tool, points: cgPoints, color: cmd.color, lineWidth: width)
            strokes.append(stroke)
            if let last = cgPoints.last {
                cursor = InkPlatterCursor(position: last, activeTool: nil)
            }
            return "Ink \(cmd.tool.rawValue) stroke committed (\(cgPoints.count) pts)."

        case .down, .hold:
            guard activeToolDown == nil else {
                throw DesktopControlError.invalidCommandArgument("Another ink tool is already down.")
            }
            guard let pt = cmd.points.first else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard pt.isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
            let cg = try validatePoint(pt)
            let width = CGFloat(cmd.size ?? Double(penWidth(for: cmd.tool)))
            activeToolDown = cmd.tool
            activeStroke = InkStroke(tool: cmd.tool, points: [cg], color: cmd.color, lineWidth: width)
            cursor = InkPlatterCursor(position: cg, activeTool: cmd.tool)
            return "Ink \(cmd.tool.rawValue) down at (\(Int(cg.x)),\(Int(cg.y)))."

        case .move:
            guard activeToolDown == cmd.tool, var stroke = activeStroke else {
                throw DesktopControlError.supplyAtLeastOneDrawingPoint
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            for pt in cmd.points {
                let cg = try validatePoint(pt)
                stroke.points.append(cg)
                cursor = InkPlatterCursor(position: cg, activeTool: cmd.tool)
            }
            activeStroke = stroke
            return "Ink \(cmd.tool.rawValue) moved (\(stroke.points.count) pts)."

        case .up, .lift:
            guard activeToolDown == cmd.tool, var stroke = activeStroke else {
                throw DesktopControlError.invalidUpSyntax
            }
            if let pt = cmd.points.first {
                let cg = try validatePoint(pt)
                stroke.points.append(cg)
                cursor = InkPlatterCursor(position: cg, activeTool: nil)
            } else {
                cursor.activeTool = nil
            }
            strokes.append(stroke)
            activeStroke = nil
            activeToolDown = nil
            return "Ink \(cmd.tool.rawValue) stroke committed (\(stroke.points.count) pts)."

        default:
            throw DesktopControlError.invalidCommandArgument("Unsupported ink gesture '\(cmd.gesture.rawValue)' for \(cmd.tool.rawValue).")
        }
    }

    private func handleEraser(_ cmd: InkCommand) throws -> String {
        switch cmd.gesture {
        case .stroke:
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            var totalErased = 0
            for pt in cmd.points {
                let cg = try validatePoint(pt)
                totalErased += eraseNear(cg)
                cursor = InkPlatterCursor(position: cg, activeTool: nil)
            }
            return "Eraser removed \(totalErased) stroke(s)."

        case .down, .hold:
            guard activeToolDown == nil else {
                throw DesktopControlError.invalidCommandArgument("Another ink tool is already down.")
            }
            guard let pt = cmd.points.first else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cg = try validatePoint(pt)
            activeToolDown = .eraser
            cursor = InkPlatterCursor(position: cg, activeTool: .eraser)
            let erased = eraseNear(cg)
            return "Eraser down at (\(Int(cg.x)),\(Int(cg.y))), removed \(erased) stroke(s)."

        case .move:
            guard activeToolDown == .eraser else {
                throw DesktopControlError.invalidCommandArgument("Eraser is not down.")
            }
            guard let pt = cmd.points.first else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cg = try validatePoint(pt)
            cursor = InkPlatterCursor(position: cg, activeTool: .eraser)
            let erased = eraseNear(cg)
            return "Eraser moved to (\(Int(cg.x)),\(Int(cg.y))), removed \(erased) stroke(s)."

        case .up, .lift:
            guard activeToolDown == .eraser else { throw DesktopControlError.invalidUpSyntax }
            var erased = 0
            if let pt = cmd.points.first {
                let cg = try validatePoint(pt)
                erased = eraseNear(cg)
                cursor = InkPlatterCursor(position: cg, activeTool: nil)
            } else {
                cursor.activeTool = nil
            }
            activeToolDown = nil
            return "Eraser lifted (removed \(erased) stroke(s))."

        default:
            throw DesktopControlError.invalidCommandArgument("Unsupported eraser gesture '\(cmd.gesture.rawValue)'.")
        }
    }

    private func handleSelection(_ cmd: InkCommand) throws -> String {
        if cmd.color != nil || cmd.size != nil || cmd.speed != nil {
            throw DesktopControlError.selectionRejectsAttributes
        }
        switch cmd.gesture {
        case .down, .hold:
            guard activeToolDown == nil else {
                throw DesktopControlError.liftSelectionFirst
            }
            guard let pt = cmd.points.first else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cg = try validatePoint(pt)
            activeToolDown = .selection
            selectionStartPoint = cg
            selection.selectionRect = CGRect(origin: cg, size: .zero)
            return "Selection started at (\(Int(cg.x)),\(Int(cg.y)))."

        case .move:
            guard activeToolDown == .selection, let start = selectionStartPoint else {
                throw DesktopControlError.supplyAtLeastOneDrawingPoint
            }
            guard let pt = cmd.points.first else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cg = try validatePoint(pt)
            selection.selectionRect = rectFrom(start, cg)
            return "Selection resized."

        case .up, .lift:
            guard activeToolDown == .selection, let start = selectionStartPoint else {
                throw DesktopControlError.invalidUpSyntax
            }
            let end = try cmd.points.first.map { try validatePoint($0) } ?? cursor.position
            let rect = rectFrom(start, end)
            selection.selectionRect = rect
            selection.selectedStrokeIDs = Set(strokes.filter { $0.boundingRect.intersects(rect) }.map(\.id))
            activeToolDown = nil
            selectionStartPoint = nil
            return "Selected \(selection.selectedStrokeIDs.count) ink stroke(s)."

        case .copy:
            guard activeToolDown != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !selection.selectedStrokeIDs.isEmpty else {
                throw DesktopControlError.invalidSelectionClipboard
            }
            selection.clipboardStrokes = strokes.filter { selection.selectedStrokeIDs.contains($0.id) }
            return "Copied \(selection.clipboardStrokes.count) ink stroke(s)."

        case .cut:
            guard activeToolDown != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !selection.selectedStrokeIDs.isEmpty else {
                throw DesktopControlError.invalidSelectionClipboard
            }
            selection.clipboardStrokes = strokes.filter { selection.selectedStrokeIDs.contains($0.id) }
            strokes.removeAll { selection.selectedStrokeIDs.contains($0.id) }
            selection.selectedStrokeIDs.removeAll()
            return "Cut \(selection.clipboardStrokes.count) ink stroke(s)."

        case .paste:
            guard activeToolDown != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !selection.clipboardStrokes.isEmpty else {
                throw DesktopControlError.invalidSelectionClipboard
            }
            let targetCenter = try cmd.points.first.map { try validatePoint($0) }
            var pasted: [InkStroke] = []
            let origBounds = selection.clipboardStrokes.reduce(CGRect.null) { $0.union($1.boundingRect) }
            let dx: CGFloat = targetCenter.map { $0.x - origBounds.midX } ?? 24.0
            let dy: CGFloat = targetCenter.map { $0.y - origBounds.midY } ?? 24.0
            for s in selection.clipboardStrokes {
                let shifted = s.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                pasted.append(InkStroke(tool: s.tool, points: shifted, color: s.color, lineWidth: s.lineWidth))
            }
            strokes.append(contentsOf: pasted)
            return "Pasted \(pasted.count) ink stroke(s)."

        default:
            throw DesktopControlError.invalidSelectionClipboard
        }
    }

    private func eraseNear(_ point: CGPoint, radius: CGFloat = 24.0) -> Int {
        let before = strokes.count
        strokes.removeAll { stroke in
            stroke.points.contains { hypot($0.x - point.x, $0.y - point.y) <= radius }
        }
        return before - strokes.count
    }

    private func penWidth(for tool: InkTool) -> CGFloat {
        switch tool {
        case .pen: return 4.0
        case .pen2: return 2.5
        case .pen3: return 6.0
        case .pen4: return 9.0
        case .pen5: return 12.0
        case .pen6: return 16.0
        case .pen7: return 22.0
        default: return 4.0
        }
    }

    private func rectFrom(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func validatePoint(_ pt: SkydiveAppEvent.Point) throws -> CGPoint {
        guard pt.x.isFinite, pt.y.isFinite,
              pt.x >= 0, pt.y >= 0,
              pt.x <= Double(pictureSize.width),
              pt.y <= Double(pictureSize.height) else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        return CGPoint(x: pt.x, y: pt.y)
    }
}
