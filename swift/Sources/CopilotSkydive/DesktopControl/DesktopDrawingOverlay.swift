import CoreGraphics
import Foundation

/// Registry and coordinator for desktop vector/glass drawings (`DesktopDrawingOverlay`),
/// enforcing unique IDs (`[a-z0-9_-]`), picture-bounds validation, and click-to-dismiss semantics.
public final class DesktopDrawingOverlay: @unchecked Sendable {
    public enum Target: Equatable, Hashable, Sendable {
        case desktop
        case display(CGDirectDisplayID)
        case canvas(String)

        public var isDesktopTarget: Bool {
            switch self {
            case .desktop, .display:
                return true
            case .canvas:
                return false
            }
        }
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

    public struct ReplacedPlatterInfo: Equatable, Sendable {
        public let id: String
        public let platterRect: CGRect
        public let platterOwnerPID: pid_t?
        public let otherPlatterRects: [CGRect]
        public let target: Target
        public let removedLabelIDs: [String]
    }

    public static let defaultPlatterReplacementIoUThreshold: CGFloat = 0.30
    public static let defaultPlatterReplacementContainmentThreshold: CGFloat = 0.85

    /// Returns `true` when `incomingRect` substantially overlaps `existingRect` enough to constitute
    /// a replacement answer card (`IoU >= 0.30`, or `>= 85%` containment of either platter), while
    /// allowing side-by-side or lightly-overlapping distinct platters (`IoU < 0.30`) to coexist.
    public static func shouldReplaceOverlappingPlatter(
        existingRect: CGRect,
        incomingRect: CGRect,
        iouThreshold: CGFloat = defaultPlatterReplacementIoUThreshold,
        containmentThreshold: CGFloat = defaultPlatterReplacementContainmentThreshold
    ) -> Bool {
        let intersection = existingRect.intersection(incomingRect)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return false
        }
        let interArea = intersection.width * intersection.height
        let existingArea = existingRect.width * existingRect.height
        let incomingArea = incomingRect.width * incomingRect.height
        guard existingArea > 0, incomingArea > 0 else { return false }
        let unionArea = existingArea + incomingArea - interArea
        guard unionArea > 0 else { return false }
        if (interArea / unionArea) >= iouThreshold {
            return true
        }
        return (interArea / existingArea) >= containmentThreshold
            || (interArea / incomingArea) >= containmentThreshold
    }

    public typealias Drawing = DesktopDrawing

    private let lock = NSLock()
    private var _activeDisplayID: CGDirectDisplayID = 0
    private var nodesByTarget: [Target: [DesktopDrawingNode]] = [:]
    private var coordinateSpacesByDisplay: [CGDirectDisplayID: DisplayCoordinateSpace] = [:]
    private var nextAutoID: Int = 1
    private var zCounter: Int = 1
    public var pictureSize: CGSize

    /// Active display ID (`0` keeps legacy `.desktop` target behavior for 100% backward compatibility;
    /// non-zero resolves `.desktop` to `.display(activeDisplayID)` so drawings persist per display).
    public var activeDisplayID: CGDirectDisplayID {
        get { lock.withLock { _activeDisplayID } }
        set { lock.withLock { _activeDisplayID = newValue } }
    }

    public init(pictureSize: CGSize = CGSize(width: 1512, height: 982)) {
        self.pictureSize = pictureSize
    }

    public func setActiveDisplay(_ displayID: CGDirectDisplayID) {
        lock.withLock {
            _activeDisplayID = displayID
        }
    }

    public func currentActiveDisplayID() -> CGDirectDisplayID {
        lock.withLock { _activeDisplayID }
    }

    public func recordCoordinateSpace(_ space: DisplayCoordinateSpace, forDisplay displayID: CGDirectDisplayID) {
        guard displayID != 0 else { return }
        lock.withLock {
            coordinateSpacesByDisplay[displayID] = space
        }
    }

    public func coordinateSpace(forDisplay displayID: CGDirectDisplayID) -> DisplayCoordinateSpace? {
        guard displayID != 0 else { return nil }
        return lock.withLock {
            coordinateSpacesByDisplay[displayID]
        }
    }

    private func resolveTargetLocked(_ target: Target) -> Target {
        switch target {
        case .desktop:
            return _activeDisplayID != 0 ? .display(_activeDisplayID) : .desktop
        case .display(let id):
            return id != 0 ? .display(id) : .desktop
        case .canvas(let name):
            return .canvas(name)
        }
    }

    public func allDrawings(for target: Target = .desktop) -> [DesktopDrawing] {
        lock.withLock {
            let resolved = resolveTargetLocked(target)
            return (nodesByTarget[resolved] ?? []).map(\.drawing)
        }
    }

    public func drawings(forDisplay displayID: CGDirectDisplayID) -> [DesktopDrawing] {
        lock.withLock {
            let key: Target = displayID != 0 ? .display(displayID) : .desktop
            return (nodesByTarget[key] ?? []).map(\.drawing)
        }
    }

    public func clearDisplay(_ displayID: CGDirectDisplayID) {
        lock.withLock {
            let key: Target = displayID != 0 ? .display(displayID) : .desktop
            nodesByTarget.removeValue(forKey: key)
        }
    }

    public func clearDesktop(for displayID: CGDirectDisplayID? = nil) {
        lock.withLock {
            let key: Target
            if let displayID {
                key = displayID != 0 ? .display(displayID) : .desktop
            } else {
                key = resolveTargetLocked(.desktop)
            }
            nodesByTarget.removeValue(forKey: key)
        }
    }

    public func allDisplayIDsWithDrawings() -> [CGDirectDisplayID] {
        lock.withLock {
            nodesByTarget.compactMap { target, nodes -> CGDirectDisplayID? in
                guard !nodes.isEmpty, case .display(let id) = target else { return nil }
                return id
            }
            .sorted()
        }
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

    /// Validates ID charset `[a-z0-9_-]` and uniqueness across desktop & canvases.
    /// Drawings on distinct displays persist independently without conflicting with each other.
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
            let resolvedTarget = resolveTargetLocked(target)
            for (existingTarget, list) in nodesByTarget {
                if list.contains(where: { $0.drawing.id == lower }) {
                    if existingTarget != resolvedTarget {
                        if existingTarget.isDesktopTarget && resolvedTarget.isDesktopTarget {
                            // Independent desktop overlays on different displays persist separately.
                            continue
                        }
                        if existingTarget.isDesktopTarget || resolvedTarget.isDesktopTarget {
                            return .ambiguousDrawingIDDesktopAndCanvas(lower)
                        }
                        return .ambiguousDrawingIDAcrossCanvases(lower)
                    }
                    // Same target: replace in-place.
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
        ownerPID: pid_t? = nil,
        validateInstalledFont: (String) -> Bool = DrawingLabelLayer.isInstalledFont
    ) throws -> String {
        try applyAndReportReplacedPlatters(
            command: command,
            target: target,
            ownerPID: ownerPID,
            validateInstalledFont: validateInstalledFont
        ).summary
    }

    /// Applies any drawing command and returns both the summary and any overlapping desktop platters
    /// atomically replaced (along with their contained labels) when placing a new desktop `platter`.
    @discardableResult
    public func applyAndReportReplacedPlatters(
        command: SkydiveAppEvent.Command,
        target: Target = .desktop,
        ownerPID: pid_t? = nil,
        validateInstalledFont: (String) -> Bool = DrawingLabelLayer.isInstalledFont
    ) throws -> (summary: String, replacedPlatters: [ReplacedPlatterInfo]) {
        if command.kind == .annotationsClear {
            let targetCanvas = command.placement?.canvasID?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let effectiveTarget: Target = {
                if let cid = targetCanvas, !cid.isEmpty {
                    return .canvas(cid)
                }
                return target
            }()
            if let rawID = command.placement?.id?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
               !rawID.isEmpty {
                if removeDrawing(id: rawID, target: effectiveTarget) {
                    return ("Cleared annotation (id=\(rawID)).", [])
                }
                let scope: String
                if case .canvas(let cid) = effectiveTarget {
                    scope = "canvas '\(cid)'"
                } else {
                    scope = "active desktop"
                }
                return ("No annotation found with id '\(rawID)' on \(scope); nothing cleared.", [])
            }
            if let cid = targetCanvas, !cid.isEmpty {
                clearAll(target: .canvas(cid))
            } else if target != .desktop {
                clearAll(target: target)
            } else if currentActiveDisplayID() != 0 {
                clearDisplay(currentActiveDisplayID())
            } else {
                clearAll()
            }
            return ("Cleared all annotations.", [])
        }

        let resolvedTarget: Target = lock.withLock {
            if let cid = command.placement?.canvasID, !cid.isEmpty {
                return .canvas(cid.lowercased())
            }
            return resolveTargetLocked(target)
        }
        let drawingID = try validateID(command.placement?.id, target: resolvedTarget)
        let style = command.style ?? SkydiveAppEvent.Style()
        let trackFace = command.placement?.trackFace ?? false
        let canvasName: String? = {
            if case .canvas(let id) = resolvedTarget { return id }
            return nil
        }()
        let pinnedOwnerPID: pid_t? = (canvasName == nil) ? ownerPID : nil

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
                lineWidth: CGFloat(style.width ?? 3.0),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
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
                lineWidth: CGFloat(style.width ?? 3.0),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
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
                lineWidth: CGFloat(style.width ?? 3.0),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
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
                lineWidth: CGFloat(style.width ?? 3.0),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
            )

        case .polyline:
            let pts = command.points ?? []
            guard pts.count >= 2 else { throw DesktopControlError.drawingSyntax(kind: "polyline") }
            for p in pts { try validatePointInPicture(p) }
            let distinct = Set(pts.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" })
            guard distinct.count >= 2 else { throw DesktopControlError.drawingSyntax(kind: "polyline") }
            if style.fillColor != nil {
                guard DesktopCommandSyntax.hasNonZeroPolygonArea(pts) else {
                    throw DesktopControlError.invalidCommandArgument(
                        "Filled polyline requires at least 3 non-collinear points. \(DesktopControlError.drawingUsageHint(for: "polyline"))"
                    )
                }
            }
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .polyline,
                targetCanvasID: canvasName,
                points: pts.map { CGPoint(x: $0.x, y: $0.y) },
                strokeColor: style.strokeColor ?? style.color,
                fillColor: style.fillColor,
                lineWidth: CGFloat(style.width ?? 3.0),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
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
                cornerRadius: CGFloat(rad),
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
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
            let hasExplicitPixelSize = (styleName == nil && style.fontSize != nil)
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
                colorName: style.color,
                hasExplicitPixelSize: hasExplicitPixelSize
            )
            let logicalLines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let lineCount = max(1, logicalLines.count)
            let maxLineWidth: CGFloat = logicalLines.reduce(0) { best, line in
                var width: CGFloat = 0
                for scalar in line.unicodeScalars {
                    width += scalar.isASCII ? (fontSize * 0.6) : fontSize
                }
                return max(best, width)
            }
            drawing = DesktopDrawing(
                id: drawingID,
                kind: .label,
                targetCanvasID: canvasName,
                rect: CGRect(x: pos.x, y: pos.y, width: max(60, maxLineWidth), height: CGFloat(lineCount) * fontSize * 1.4),
                text: text,
                textStyle: ts,
                trackFace: trackFace,
                ownerPID: pinnedOwnerPID
            )

        default:
            throw DesktopControlError.unknownDrawingCommand
        }

        let replacedPlatters: [ReplacedPlatterInfo] = lock.withLock {
            let node = DesktopDrawingNode(drawing: drawing, zIndex: zCounter, createdAtMonotonic: ProcessInfo.processInfo.systemUptime)
            zCounter += 1
            var list = nodesByTarget[resolvedTarget, default: []]
            var replaced: [ReplacedPlatterInfo] = []

            if drawing.kind == .platter && resolvedTarget.isDesktopTarget, let incomingRect = drawing.rect {
                let candidates = list.filter { existing in
                    guard existing.drawing.kind == .platter else { return false }
                    if let oldPID = existing.drawing.ownerPID, let newPID = drawing.ownerPID, oldPID != newPID {
                        return false
                    }
                    if existing.drawing.id == drawing.id {
                        return true
                    }
                    return Self.shouldReplaceOverlappingPlatter(
                        existingRect: existing.drawing.boundingRect,
                        incomingRect: incomingRect
                    )
                }
                if !candidates.isEmpty {
                    let replacedIDs = Set(candidates.map(\.drawing.id))
                    let survivingOtherPlatterRects = list
                        .filter { $0.drawing.kind == .platter && !replacedIDs.contains($0.drawing.id) }
                        .map { $0.drawing.boundingRect }
                    var removedLabelsByPlatterID: [String: [String]] = [:]
                    var removedLabelIDSet = Set<String>()

                    for oldNode in candidates {
                        let oldRect = oldNode.drawing.boundingRect
                        let oldPID = oldNode.drawing.ownerPID
                        let expandedOld = oldRect.insetBy(dx: -4, dy: -4)
                        for labelNode in list where labelNode.drawing.kind == .label {
                            guard !removedLabelIDSet.contains(labelNode.drawing.id) else { continue }
                            if let pPID = oldPID, let lPID = labelNode.drawing.ownerPID, pPID != lPID {
                                continue
                            }
                            let labelRect = labelNode.drawing.boundingRect
                            let origin = labelNode.drawing.rect?.origin ?? labelNode.drawing.points.first ?? labelRect.origin
                            let center = CGPoint(x: labelRect.midX, y: labelRect.midY)
                            guard expandedOld.contains(origin) || expandedOld.contains(center) else {
                                continue
                            }
                            let insideSurviving = survivingOtherPlatterRects.contains { other in
                                let expandedOther = other.insetBy(dx: -4, dy: -4)
                                return expandedOther.contains(origin) || expandedOther.contains(center)
                            }
                            guard !insideSurviving else { continue }
                            removedLabelIDSet.insert(labelNode.drawing.id)
                            removedLabelsByPlatterID[oldNode.drawing.id, default: []].append(labelNode.drawing.id)
                        }
                    }

                    list.removeAll { existing in
                        replacedIDs.contains(existing.drawing.id) || removedLabelIDSet.contains(existing.drawing.id)
                    }
                    replaced = candidates.map { oldNode in
                        ReplacedPlatterInfo(
                            id: oldNode.drawing.id,
                            platterRect: oldNode.drawing.boundingRect,
                            platterOwnerPID: oldNode.drawing.ownerPID,
                            otherPlatterRects: survivingOtherPlatterRects,
                            target: resolvedTarget,
                            removedLabelIDs: removedLabelsByPlatterID[oldNode.drawing.id] ?? []
                        )
                    }
                }
            }

            list.removeAll { $0.drawing.id == drawing.id }
            list.append(node)
            nodesByTarget[resolvedTarget] = list
            return replaced
        }
        return ("Drew \(drawing.kind.rawValue) (id=\(drawing.id)).", replacedPlatters)
    }

    /// Plain left-click hit test: dismisses the topmost matching annotation and returns `true` (so caller reports `"Dismissed annotation."`).
    @discardableResult
    public func dismissAnnotationAt(point: CGPoint, target: Target = .desktop) -> Bool {
        lock.withLock {
            let resolved = resolveTargetLocked(target)
            guard var list = nodesByTarget[resolved], !list.isEmpty else { return false }
            for idx in stride(from: list.count - 1, through: 0, by: -1) {
                let bounds = list[idx].drawing.boundingRect.insetBy(dx: -8, dy: -8)
                if bounds.contains(point) {
                    list.remove(at: idx)
                    if list.isEmpty {
                        nodesByTarget.removeValue(forKey: resolved)
                    } else {
                        nodesByTarget[resolved] = list
                    }
                    return true
                }
            }
            return false
        }
    }

    /// Returns the kind of a drawing matching `id` strictly within `target` (no cross-target fallback).
    public func drawingKind(id rawID: String, target: Target) -> DesktopDrawing.Kind? {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return lock.withLock {
            let resolved = resolveTargetLocked(target)
            return nodesByTarget[resolved]?.first(where: { $0.drawing.id == normalized })?.drawing.kind
        }
    }

    /// Strictly target-scoped removal of a single drawing matching `id` on `target`.
    /// Never falls back to other displays or canvases, and never triggers a full clear on miss.
    /// When `matchingOwnerPID` is supplied (> 0) and the existing drawing carries a pinned `ownerPID`,
    /// refuses to delete another app's drawing.
    /// Preserves PR #129's atomic platter deletion: removing a `.platter` deletes its unshared
    /// contained `.label` drawings on the same target, while removing a `.label` never deletes its platter.
    @discardableResult
    public func removeDrawing(
        id rawID: String,
        target: Target,
        matchingOwnerPID: pid_t? = nil
    ) -> Bool {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let requiredPID: pid_t? = (matchingOwnerPID ?? 0) > 0 ? matchingOwnerPID : nil
        return lock.withLock {
            let resolved = resolveTargetLocked(target)
            guard var list = nodesByTarget[resolved], !list.isEmpty else { return false }
            guard let matched = list.first(where: { $0.drawing.id == normalized }) else {
                return false
            }
            if let requiredPID, let existingPID = matched.drawing.ownerPID, existingPID != requiredPID {
                return false
            }
            if matched.drawing.kind == .platter {
                return removePlatterLocked(normalizedID: normalized, from: resolved)?.removed ?? false
            }
            let before = list.count
            list.removeAll { $0.drawing.id == normalized }
            guard list.count != before else { return false }
            if list.isEmpty {
                nodesByTarget.removeValue(forKey: resolved)
            } else {
                nodesByTarget[resolved] = list
            }
            return true
        }
    }

    /// Translates a drawing matching `id` in picture coordinates strictly within `target` (clamped to `pictureSize`).
    /// Returns the actual applied delta in picture pixels, or `nil` if the drawing was not found.
    @discardableResult
    public func translateDrawing(id rawID: String, delta: CGPoint, target: Target = .desktop) -> CGPoint? {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, delta.x.isFinite, delta.y.isFinite else { return nil }
        return lock.withLock {
            let resolved = resolveTargetLocked(target)
            guard var list = nodesByTarget[resolved],
                  let idx = list.firstIndex(where: { $0.drawing.id == normalized }) else {
                return nil
            }
            var drawing = list[idx].drawing
            let bounds = drawing.boundingRect
            let maxW = max(1.0, pictureSize.width)
            let maxH = max(1.0, pictureSize.height)
            let clampedDX = min(max(-bounds.minX, delta.x), max(0, maxW - bounds.maxX))
            let clampedDY = min(max(-bounds.minY, delta.y), max(0, maxH - bounds.maxY))
            if abs(clampedDX) < 1e-4 && abs(clampedDY) < 1e-4 {
                return .zero
            }
            if var r = drawing.rect {
                r.origin.x += clampedDX
                r.origin.y += clampedDY
                drawing.rect = r
            }
            if var c = drawing.center {
                c.x += clampedDX
                c.y += clampedDY
                drawing.center = c
            }
            if var s = drawing.startPoint {
                s.x += clampedDX
                s.y += clampedDY
                drawing.startPoint = s
            }
            if var e = drawing.endPoint {
                e.x += clampedDX
                e.y += clampedDY
                drawing.endPoint = e
            }
            if !drawing.points.isEmpty {
                drawing.points = drawing.points.map { CGPoint(x: $0.x + clampedDX, y: $0.y + clampedDY) }
            }
            list[idx].drawing = drawing
            nodesByTarget[resolved] = list
            return CGPoint(x: clampedDX, y: clampedDY)
        }
    }

    /// Removes any drawing matching `id` (case-insensitive) from the active desktop/display target,
    /// falling back to other targets if not found on the active target.
    @discardableResult
    public func removeDrawing(id rawID: String) -> Bool {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return lock.withLock {
            func removeFromTarget(_ key: Target) -> Bool {
                guard var list = nodesByTarget[key], !list.isEmpty else { return false }
                let before = list.count
                list.removeAll { $0.drawing.id == normalized }
                guard list.count != before else { return false }
                if list.isEmpty {
                    nodesByTarget.removeValue(forKey: key)
                } else {
                    nodesByTarget[key] = list
                }
                return true
            }
            let activeTarget = resolveTargetLocked(.desktop)
            if removeFromTarget(activeTarget) {
                return true
            }
            var removedAny = false
            for key in Array(nodesByTarget.keys) where key != activeTarget {
                if removeFromTarget(key) {
                    removedAny = true
                }
            }
            return removedAny
        }
    }

    /// Updates the picture-space `rect` of a matching `.platter` drawing (case-insensitive ID),
    /// searching the active desktop/display target first before falling back to other targets.
    @discardableResult
    public func updatePlatterRect(id rawID: String, rect: CGRect) -> Bool {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return false
        }
        return lock.withLock {
            func updateInTarget(_ key: Target) -> Bool {
                guard var list = nodesByTarget[key], !list.isEmpty else { return false }
                guard let idx = list.firstIndex(where: { $0.drawing.id == normalized && $0.drawing.kind == .platter }) else {
                    return false
                }
                list[idx].drawing.rect = rect
                nodesByTarget[key] = list
                return true
            }
            let activeTarget = resolveTargetLocked(.desktop)
            if updateInTarget(activeTarget) {
                return true
            }
            for key in Array(nodesByTarget.keys) where key != activeTarget {
                if updateInTarget(key) {
                    return true
                }
            }
            return false
        }
    }

    /// Updates the picture-space origin of a matching `.label` drawing (case-insensitive ID),
    /// searching the active desktop/display target first before falling back to other targets.
    @discardableResult
    public func updateLabelOrigin(id rawID: String, origin: CGPoint) -> Bool {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, origin.x.isFinite, origin.y.isFinite else {
            return false
        }
        return lock.withLock {
            func updateInTarget(_ key: Target) -> Bool {
                guard var list = nodesByTarget[key], !list.isEmpty else { return false }
                guard let idx = list.firstIndex(where: { $0.drawing.id == normalized && $0.drawing.kind == .label }) else {
                    return false
                }
                if var existingRect = list[idx].drawing.rect {
                    existingRect.origin = origin
                    list[idx].drawing.rect = existingRect
                } else {
                    list[idx].drawing.rect = CGRect(origin: origin, size: CGSize(width: 60, height: 24))
                }
                nodesByTarget[key] = list
                return true
            }
            let activeTarget = resolveTargetLocked(.desktop)
            if updateInTarget(activeTarget) {
                return true
            }
            for key in Array(nodesByTarget.keys) where key != activeTarget {
                if updateInTarget(key) {
                    return true
                }
            }
            return false
        }
    }

    private typealias PlatterRemovalResult = (
        removed: Bool,
        platterRect: CGRect?,
        platterOwnerPID: pid_t?,
        otherPlatterRects: [CGRect],
        target: Target?,
        removedLabelIDs: [String]
    )

    private func removePlatterLocked(normalizedID: String, from key: Target) -> PlatterRemovalResult? {
        guard var list = nodesByTarget[key], !list.isEmpty else { return nil }
        guard let platterIndex = list.firstIndex(where: {
            $0.drawing.id == normalizedID && $0.drawing.kind == .platter
        }) else {
            return nil
        }
        let platterRect = list[platterIndex].drawing.boundingRect
        let platterOwnerPID = list[platterIndex].drawing.ownerPID
        let otherPlatterRects = list
            .filter { $0.drawing.kind == .platter && $0.drawing.id != normalizedID }
            .map { $0.drawing.boundingRect }

        let expandedPlatter = platterRect.insetBy(dx: -4, dy: -4)
        var removedLabelIDs: [String] = []
        list.removeAll { node in
            if node.drawing.id == normalizedID && node.drawing.kind == .platter {
                return true
            }
            guard node.drawing.kind == .label else { return false }
            if let pPID = platterOwnerPID, let lPID = node.drawing.ownerPID, pPID != lPID {
                return false
            }
            let labelRect = node.drawing.boundingRect
            let origin = node.drawing.rect?.origin ?? node.drawing.points.first ?? labelRect.origin
            let center = CGPoint(x: labelRect.midX, y: labelRect.midY)
            let insideRemoved = expandedPlatter.contains(origin) || expandedPlatter.contains(center)
            guard insideRemoved else { return false }
            let insideOther = otherPlatterRects.contains { other in
                let expandedOther = other.insetBy(dx: -4, dy: -4)
                return expandedOther.contains(origin) || expandedOther.contains(center)
            }
            if insideOther {
                return false
            }
            removedLabelIDs.append(node.drawing.id)
            return true
        }
        if list.isEmpty {
            nodesByTarget.removeValue(forKey: key)
        } else {
            nodesByTarget[key] = list
        }
        return (true, platterRect, platterOwnerPID, otherPlatterRects, key, removedLabelIDs)
    }

    /// Strictly target-scoped atomic removal of a `.platter` drawing and its unshared contained `.label` drawings.
    /// Never falls back to other displays or canvases.
    public func removePlatterAndContainedLabels(id rawID: String, target: Target) -> (
        removed: Bool,
        platterRect: CGRect?,
        platterOwnerPID: pid_t?,
        otherPlatterRects: [CGRect],
        target: Target?,
        removedLabelIDs: [String]
    ) {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return (false, nil, nil, [], nil, [])
        }
        return lock.withLock {
            let resolved = resolveTargetLocked(target)
            return removePlatterLocked(normalizedID: normalized, from: resolved) ?? (false, nil, nil, [], nil, [])
        }
    }

    /// Atomically removes the `.platter` drawing matching `id` (searching the active desktop/display
    /// target first, then other targets) AND any `.label` drawings on the same target whose origin or
    /// center falls inside that platter's picture rect and not inside any other surviving `.platter`.
    public func removePlatterAndContainedLabels(id rawID: String) -> (
        removed: Bool,
        platterRect: CGRect?,
        platterOwnerPID: pid_t?,
        otherPlatterRects: [CGRect],
        target: Target?,
        removedLabelIDs: [String]
    ) {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return (false, nil, nil, [], nil, [])
        }
        return lock.withLock {
            let activeTarget = resolveTargetLocked(.desktop)
            if let result = removePlatterLocked(normalizedID: normalized, from: activeTarget) {
                return result
            }
            for key in Array(nodesByTarget.keys) where key != activeTarget {
                if let result = removePlatterLocked(normalizedID: normalized, from: key) {
                    return result
                }
            }
            return (false, nil, nil, [], nil, [])
        }
    }

    @discardableResult
    public func hitTestDismiss(at point: CGPoint, target: Target = .desktop) -> Bool {
        dismissAnnotationAt(point: point, target: target)
    }

    public func clearAll(target: Target? = nil) {
        lock.withLock {
            if let target {
                let resolved = resolveTargetLocked(target)
                nodesByTarget.removeValue(forKey: resolved)
            } else {
                nodesByTarget.removeAll()
            }
        }
    }

    /// Returns `true` if any desktop target (`.desktop` or `.display(...)`) holds at least one drawing.
    public func hasDesktopDrawings() -> Bool {
        lock.withLock {
            nodesByTarget.contains { target, nodes in
                target.isDesktopTarget && !nodes.isEmpty
            }
        }
    }

    /// Clears all desktop targets (`.desktop` and `.display(...)`) across all displays while preserving
    /// standalone floating canvas drawings (`.canvas(...)`). Returns `true` if any drawing was removed.
    @discardableResult
    public func clearAllDesktopTargets() -> Bool {
        lock.withLock {
            var removedAny = false
            nodesByTarget = nodesByTarget.filter { target, nodes in
                if target.isDesktopTarget {
                    if !nodes.isEmpty { removedAny = true }
                    return false
                }
                return true
            }
            return removedAny
        }
    }

    public func clearAllCanvases() {
        lock.withLock {
            nodesByTarget = nodesByTarget.filter { target, _ in
                if case .canvas = target { return false }
                return true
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
