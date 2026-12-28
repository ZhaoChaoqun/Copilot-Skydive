import AppKit
import Combine
import SwiftUI

// MARK: - 1. InkTracking Per-Group Hover Close Hit-Tester (Pure & Unit-Testable)

public struct InkCluster: Equatable, Sendable {
    public let key: String
    public let shapeIDs: [UUID]
    public let bounds: CGRect
    public let strokeBounds: [CGRect]
    public let displayID: CGDirectDisplayID?

    public init(
        key: String,
        shapeIDs: [UUID],
        bounds: CGRect,
        strokeBounds: [CGRect],
        displayID: CGDirectDisplayID? = nil
    ) {
        self.key = key
        self.shapeIDs = shapeIDs
        self.bounds = bounds
        self.strokeBounds = strokeBounds
        self.displayID = displayID
    }
}

public enum InkCloseTarget: Equatable, Sendable {
    case inkCluster(key: String, shapeIDs: [UUID], bounds: CGRect, strokeBounds: [CGRect])
    case shapeGroup(key: String, shapeIDs: [UUID], bounds: CGRect)
    case label(id: String, bounds: CGRect)
    case platter(id: String, bounds: CGRect)

    public var bounds: CGRect {
        switch self {
        case .inkCluster(_, _, let b, _), .shapeGroup(_, _, let b), .label(_, let b), .platter(_, let b):
            return b
        }
    }

    public var tooltip: String {
        switch self {
        case .inkCluster: return "擦除此手绘"
        case .shapeGroup: return "擦除此图形"
        case .label: return "关闭此标签"
        case .platter: return "关闭毛玻璃底板"
        }
    }
}

public enum InkCloseHitTester {
    public static let closeButtonSize: CGFloat = 24
    public static let hoverSlop: CGFloat = 16
    /// Spatial Union-Find clustering threshold (exact edge-to-edge gap in screen points)
    /// for merging nearby ungrouped desktop `ink_*` strokes on the same display into one cluster.
    public static let inkClusterGap: CGFloat = 36
    /// Edge inset (screen points) keeping the 24×24pt `×` center clear of display/visibleFrame borders.
    public static let visibleEdgeInset: CGFloat = 22

    public static func clusterKey(for shape: DrawnShape) -> String {
        if let g = shape.group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            return "group:\(g.lowercased())"
        }
        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return "id:\(sid.lowercased())"
        }
        return "uuid:\(shape.id.uuidString.lowercased())"
    }

    /// Returns `true` for ungrouped desktop `ink_*` pen strokes eligible for spatial Union-Find clustering.
    public static func isSpatialInkStroke(_ shape: DrawnShape) -> Bool {
        guard shape.kind == .pen, shape.canvasID == nil else { return false }
        if let g = shape.group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            return false
        }
        guard let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !sid.isEmpty else {
            return false
        }
        return sid.hasPrefix("ink_") && !sid.hasPrefix("ink_text_")
    }

    private static func rectsWithinGap(_ a: CGRect, _ b: CGRect, gap: CGFloat) -> Bool {
        let dx = max(0, max(a.minX - b.maxX, b.minX - a.maxX))
        let dy = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        return max(dx, dy) <= gap
    }

    private static func pointToSegmentDistanceSquared(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lenSq = abx * abx + aby * aby
        if lenSq <= 1e-6 {
            let dx = p.x - a.x
            let dy = p.y - a.y
            return dx * dx + dy * dy
        }
        let t = min(1.0, max(0.0, ((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq))
        let dx = p.x - (a.x + t * abx)
        let dy = p.y - (a.y + t * aby)
        return dx * dx + dy * dy
    }

    private static func cross2D(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    private static func segmentsProperlyCross(_ p1: CGPoint, _ p2: CGPoint, _ q1: CGPoint, _ q2: CGPoint) -> Bool {
        let d1 = cross2D(p1, p2, q1)
        let d2 = cross2D(p1, p2, q2)
        let d3 = cross2D(q1, q2, p1)
        let d4 = cross2D(q1, q2, p2)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0))
            && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }

    private static func segmentToSegmentDistanceSquared(
        _ p1: CGPoint,
        _ p2: CGPoint,
        _ q1: CGPoint,
        _ q2: CGPoint
    ) -> CGFloat {
        if segmentsProperlyCross(p1, p2, q1, q2) {
            return 0
        }
        return min(
            min(pointToSegmentDistanceSquared(p1, q1, q2), pointToSegmentDistanceSquared(p2, q1, q2)),
            min(pointToSegmentDistanceSquared(q1, p1, p2), pointToSegmentDistanceSquared(q2, p1, p2))
        )
    }

    /// Broad-phase AABB filter followed by exact polyline segment-to-segment distance when
    /// stroke vertices are present, preventing long diagonal strokes from false-merging with
    /// distant strokes inside their empty bounding-box corners.
    private static func strokesWithinGap(
        _ a: DrawnShape,
        rectA: CGRect,
        _ b: DrawnShape,
        rectB: CGRect,
        gap: CGFloat
    ) -> Bool {
        guard rectsWithinGap(rectA, rectB, gap: gap) else { return false }
        guard let ptsA = a.points, !ptsA.isEmpty,
              let ptsB = b.points, !ptsB.isEmpty else {
            return true
        }
        let thresholdSq = gap * gap
        let segCountA = max(1, ptsA.count - 1)
        let segCountB = max(1, ptsB.count - 1)
        for i in 0..<segCountA {
            let a0 = ptsA[i]
            let a1 = (ptsA.count > 1) ? ptsA[i + 1] : a0
            for j in 0..<segCountB {
                let b0 = ptsB[j]
                let b1 = (ptsB.count > 1) ? ptsB[j + 1] : b0
                if segmentToSegmentDistanceSquared(a0, a1, b0, b1) <= thresholdSq {
                    return true
                }
            }
        }
        return false
    }

    private static func pointHitsShape(_ point: CGPoint, shape: DrawnShape, slop: CGFloat) -> Bool {
        guard shape.screenBounds.insetBy(dx: -slop, dy: -slop).contains(point) else {
            return false
        }
        guard shape.kind == .pen, let pts = shape.points, !pts.isEmpty else {
            return true
        }
        let radius = slop + max(1.0, shape.lineWidth * 0.5)
        let radiusSq = radius * radius
        if pts.count == 1 {
            return pointToSegmentDistanceSquared(point, pts[0], pts[0]) <= radiusSq
        }
        for i in 0..<(pts.count - 1) {
            if pointToSegmentDistanceSquared(point, pts[i], pts[i + 1]) <= radiusSq {
                return true
            }
        }
        return false
    }

    private static func resolveLiveActiveTarget(
        _ activeTarget: InkCloseTarget,
        shapes: [DrawnShape],
        labels: [FloatingLabel],
        platters: [GlassPlatter]
    ) -> InkCloseTarget? {
        switch activeTarget {
        case .platter(let id, _):
            guard let live = platters.first(where: { $0.id == id }) else { return nil }
            return .platter(id: live.id, bounds: live.screenRect)
        case .label(let id, _):
            guard labels.contains(where: { $0.id == id }) else { return nil }
            return activeTarget
        case .inkCluster(let key, _, _, _):
            guard let live = buildIndexedInkClusters(from: shapes, gap: inkClusterGap)
                .first(where: { $0.cluster.key == key })?.cluster else {
                return nil
            }
            return .inkCluster(
                key: live.key,
                shapeIDs: live.shapeIDs,
                bounds: live.bounds,
                strokeBounds: live.strokeBounds
            )
        case .shapeGroup(let key, _, _):
            let members = shapes.filter { !isSpatialInkStroke($0) && clusterKey(for: $0) == key }
            guard let first = members.first else { return nil }
            let unionBounds = members.dropFirst().reduce(first.screenBounds) { $0.union($1.screenBounds) }
            return .shapeGroup(key: key, shapeIDs: members.map(\.id), bounds: unionBounds)
        }
    }

    private static func closeHitRect(
        for bounds: CGRect,
        displayBounds: CGRect,
        visibleBounds: CGRect?
    ) -> CGRect {
        let closeCenter = closeButtonCenterCG(
            for: bounds,
            displayBounds: displayBounds,
            visibleBounds: visibleBounds
        )
        return CGRect(
            x: closeCenter.x - closeButtonSize * 0.75,
            y: closeCenter.y - closeButtonSize * 0.75,
            width: closeButtonSize * 1.5,
            height: closeButtonSize * 1.5
        )
    }

    private struct IndexedInkCluster {
        let cluster: InkCluster
        let memberShapes: [DrawnShape]
        let maxZIndex: Int
    }

    private static func buildIndexedInkClusters(
        from shapes: [DrawnShape],
        gap: CGFloat
    ) -> [IndexedInkCluster] {
        var originalIndices: [Int] = []
        var inkShapes: [DrawnShape] = []
        var rects: [CGRect] = []
        for (idx, shape) in shapes.enumerated() where isSpatialInkStroke(shape) {
            originalIndices.append(idx)
            inkShapes.append(shape)
            rects.append(shape.screenBounds)
        }
        let count = inkShapes.count
        guard count > 0 else { return [] }

        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var cur = x
            while parent[cur] != root {
                let next = parent[cur]
                parent[cur] = root
                cur = next
            }
            return root
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            guard ra != rb else { return }
            if ra < rb {
                parent[rb] = ra
            } else {
                parent[ra] = rb
            }
        }

        if count > 1 {
            for i in 0..<(count - 1) {
                let dispI = inkShapes[i].displayID
                let shapeI = inkShapes[i]
                let rectI = rects[i]
                for j in (i + 1)..<count {
                    guard inkShapes[j].displayID == dispI else { continue }
                    if strokesWithinGap(shapeI, rectA: rectI, inkShapes[j], rectB: rects[j], gap: gap) {
                        unite(i, j)
                    }
                }
            }
        }

        var rootOrder: [Int] = []
        var membersByRoot: [Int: [Int]] = [:]
        for i in 0..<count {
            let root = find(i)
            if membersByRoot[root] == nil {
                rootOrder.append(root)
                membersByRoot[root] = [i]
            } else {
                membersByRoot[root]?.append(i)
            }
        }

        var results: [IndexedInkCluster] = []
        results.reserveCapacity(rootOrder.count)
        for root in rootOrder {
            guard let members = membersByRoot[root], let firstIdx = members.first else { continue }
            let anchorShape = inkShapes[firstIdx]
            let anchorID = anchorShape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ?? anchorShape.id.uuidString.lowercased()
            let memberShapes = members.map { inkShapes[$0] }
            let shapeIDs = memberShapes.map(\.id)
            let strokeBounds = members.map { rects[$0] }
            let unionBounds = strokeBounds.dropFirst().reduce(strokeBounds[0]) { $0.union($1) }
            let maxZ = members.map { originalIndices[$0] }.max() ?? originalIndices[firstIdx]
            results.append(
                IndexedInkCluster(
                    cluster: InkCluster(
                        key: "ink_cluster:\(anchorID)",
                        shapeIDs: shapeIDs,
                        bounds: unionBounds,
                        strokeBounds: strokeBounds,
                        displayID: anchorShape.displayID
                    ),
                    memberShapes: memberShapes,
                    maxZIndex: maxZ
                )
            )
        }
        results.sort { $0.maxZIndex < $1.maxZIndex }
        return results
    }

    /// Deterministically clusters ungrouped desktop `ink_*` shapes on the same display via Union-Find
    /// over bounding rects expanded by `gap` (screen points), ordered by ascending top-most z-index.
    public static func inkClusters(
        from shapes: [DrawnShape],
        gap: CGFloat = inkClusterGap
    ) -> [InkCluster] {
        buildIndexedInkClusters(from: shapes, gap: gap).map(\.cluster)
    }

    public static func estimatedLabelBounds(
        for label: FloatingLabel,
        displayBounds: CGRect,
        visibleBounds: CGRect? = nil,
        platterLocalRects: [CGRect] = [],
        faceTrackingOffsets: [String: CGSize] = [:]
    ) -> CGRect {
        let visibleLocalRect: CGRect? = visibleBounds.map { vb in
            CGRect(
                x: vb.minX - displayBounds.minX,
                y: vb.minY - displayBounds.minY,
                width: vb.width,
                height: vb.height
            )
        }
        let layout = FloatingLabelBadgeView.resolveLayout(
            for: label,
            canvasSize: displayBounds.size,
            visibleLocalRect: visibleLocalRect,
            clampToDesktopInsets: true,
            topInset: 0,
            platterLocalRects: platterLocalRects
        )
        let faceDelta: CGSize = label.resolvedFaceAnchorID.flatMap { faceTrackingOffsets[$0] } ?? .zero
        return layout.estimatedRect.offsetBy(
            dx: displayBounds.minX + faceDelta.width,
            dy: displayBounds.minY + faceDelta.height
        )
    }

    public static func closeButtonCenterCG(
        for bounds: CGRect,
        displayBounds: CGRect,
        visibleBounds: CGRect? = nil
    ) -> CGPoint {
        let half = closeButtonSize * 0.5
        let rawX = bounds.maxX + 6
        let rawY = bounds.minY - 6
        let edgeInset = max(visibleEdgeInset, half + 6)
        if let visible = visibleBounds {
            let clipped = displayBounds.intersection(visible)
            let safeRect = (!clipped.isNull && clipped.width > 0 && clipped.height > 0) ? clipped : displayBounds
            let minX = safeRect.minX + edgeInset
            let maxX = max(minX, safeRect.maxX - edgeInset)
            let minY = safeRect.minY + edgeInset
            let maxY = max(minY, safeRect.maxY - edgeInset)
            return CGPoint(
                x: min(max(rawX, minX), maxX),
                y: min(max(rawY, minY), maxY)
            )
        }
        let minX = displayBounds.minX + edgeInset
        let maxX = max(minX, displayBounds.maxX - edgeInset)
        let minY = displayBounds.minY + max(edgeInset, half + 30)
        let maxY = max(minY, displayBounds.maxY - edgeInset)
        return CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
    }

    private static func enclosingPlatter(
        for label: FloatingLabel,
        labelBounds: CGRect,
        platters: [GlassPlatter],
        displayBounds: CGRect
    ) -> GlassPlatter? {
        guard !platters.isEmpty else { return nil }
        let rawAnchor = CGPoint(
            x: displayBounds.minX + CGFloat(label.x) * displayBounds.width,
            y: displayBounds.minY + CGFloat(label.y) * displayBounds.height
        )
        let boundsCenter = CGPoint(x: labelBounds.midX, y: labelBounds.midY)
        for platter in platters.reversed() {
            if let ld = label.displayID, let pd = platter.displayID, ld != pd {
                continue
            }
            let expanded = platter.screenRect.insetBy(dx: -4, dy: -4)
            if expanded.contains(rawAnchor) || expanded.contains(boundsCenter) {
                return platter
            }
        }
        return nil
    }

    public static func hitTest(
        cursorCGPoint: CGPoint,
        shapes: [DrawnShape],
        labels: [FloatingLabel],
        platters: [GlassPlatter] = [],
        displayBounds: CGRect,
        visibleBounds: CGRect? = nil,
        platterLocalRects: [CGRect] = [],
        activeTarget: InkCloseTarget? = nil,
        faceTrackingOffsets: [String: CGSize] = [:]
    ) -> InkCloseTarget? {
        // 0. If the user is moving onto an already-visible `×` button (`activeTarget.closeRect`),
        //    keep that target pinned first so a higher z-order stroke/dot can never steal the close click.
        if let active = activeTarget,
           closeHitRect(
               for: active.bounds,
               displayBounds: displayBounds,
               visibleBounds: visibleBounds
           ).contains(cursorCGPoint),
           let liveActive = resolveLiveActiveTarget(active, shapes: shapes, labels: labels, platters: platters) {
            return liveActive
        }

        let effectivePlatterLocalRects: [CGRect] = platterLocalRects.isEmpty
            ? platters.map { $0.screenRect.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY) }
            : platterLocalRects

        // 1. Prefer top-most frosted platters directly under cursor
        //    so hovering any text line inside a platter card dismisses the entire card atomically.
        for platter in platters.reversed() {
            if platter.screenRect.contains(cursorCGPoint) {
                return .platter(id: platter.id, bounds: platter.screenRect)
            }
        }

        // 2. Top-most floating labels (if enclosed by a platter, promote to the owning platter card;
        //    standalone floating labels like `ink text1` pills outside platters keep their own `×`).
        for label in labels.reversed() {
            let bounds = estimatedLabelBounds(
                for: label,
                displayBounds: displayBounds,
                visibleBounds: visibleBounds,
                platterLocalRects: effectivePlatterLocalRects,
                faceTrackingOffsets: faceTrackingOffsets
            )
            if bounds.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) {
                if let owner = enclosingPlatter(
                    for: label,
                    labelBounds: bounds,
                    platters: platters,
                    displayBounds: displayBounds
                ) {
                    return .platter(id: owner.id, bounds: owner.screenRect)
                }
                return .label(id: label.id, bounds: bounds)
            }
        }

        // 3. Platter hover slop outside edges (after standalone labels so an adjacent standalone pill wins).
        for platter in platters.reversed() {
            if platter.screenRect.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) {
                return .platter(id: platter.id, bounds: platter.screenRect)
            }
        }

        // 4. Spatial `InkCluster`s (ungrouped desktop `ink_*` strokes) + explicit `.shapeGroup`s,
        //    evaluated in descending top-most z-order using exact per-stroke segment geometry
        //    (never empty union-box corners or unrevealed virtual closeRects).
        enum ShapeCandidate {
            case ink(InkCluster, memberShapes: [DrawnShape], maxZ: Int)
            case group(key: String, shapeIDs: [UUID], bounds: CGRect, memberShapes: [DrawnShape], maxZ: Int)

            var maxZIndex: Int {
                switch self {
                case .ink(_, _, let z), .group(_, _, _, _, let z): return z
                }
            }
        }

        var candidates: [ShapeCandidate] = buildIndexedInkClusters(from: shapes, gap: inkClusterGap)
            .map { .ink($0.cluster, memberShapes: $0.memberShapes, maxZ: $0.maxZIndex) }

        var groupOrder: [String] = []
        var groupedIDs: [String: [UUID]] = [:]
        var groupedBounds: [String: CGRect] = [:]
        var groupedMembers: [String: [DrawnShape]] = [:]
        var groupedMaxZ: [String: Int] = [:]
        for (idx, shape) in shapes.enumerated() where !isSpatialInkStroke(shape) {
            let key = clusterKey(for: shape)
            if groupedIDs[key] == nil {
                groupOrder.append(key)
                groupedIDs[key] = [shape.id]
                groupedBounds[key] = shape.screenBounds
                groupedMembers[key] = [shape]
                groupedMaxZ[key] = idx
            } else {
                groupedIDs[key]?.append(shape.id)
                if let prev = groupedBounds[key] {
                    groupedBounds[key] = prev.union(shape.screenBounds)
                }
                groupedMembers[key]?.append(shape)
                groupedMaxZ[key] = idx
            }
        }
        for key in groupOrder {
            guard let ids = groupedIDs[key],
                  let bounds = groupedBounds[key],
                  let members = groupedMembers[key],
                  let maxZ = groupedMaxZ[key] else { continue }
            candidates.append(.group(key: key, shapeIDs: ids, bounds: bounds, memberShapes: members, maxZ: maxZ))
        }

        candidates.sort { $0.maxZIndex > $1.maxZIndex }

        for candidate in candidates {
            switch candidate {
            case .ink(let cluster, let memberShapes, _):
                if memberShapes.contains(where: { shape in
                    let delta = shape.resolvedFaceAnchorID.flatMap { faceTrackingOffsets[$0] } ?? .zero
                    let adjustedCursor = CGPoint(x: cursorCGPoint.x - delta.width, y: cursorCGPoint.y - delta.height)
                    return pointHitsShape(adjustedCursor, shape: shape, slop: hoverSlop)
                }) {
                    let offsetMemberBounds: [CGRect] = memberShapes.map { shape in
                        let delta = shape.resolvedFaceAnchorID.flatMap { faceTrackingOffsets[$0] } ?? .zero
                        return shape.screenBounds.offsetBy(dx: delta.width, dy: delta.height)
                    }
                    let unionBounds = offsetMemberBounds.first.map { first in
                        offsetMemberBounds.dropFirst().reduce(first) { $0.union($1) }
                    } ?? cluster.bounds
                    return .inkCluster(
                        key: cluster.key,
                        shapeIDs: cluster.shapeIDs,
                        bounds: unionBounds,
                        strokeBounds: offsetMemberBounds
                    )
                }

            case .group(let key, let ids, let bounds, let memberShapes, _):
                if memberShapes.contains(where: { shape in
                    let delta = shape.resolvedFaceAnchorID.flatMap { faceTrackingOffsets[$0] } ?? .zero
                    let adjustedCursor = CGPoint(x: cursorCGPoint.x - delta.width, y: cursorCGPoint.y - delta.height)
                    return pointHitsShape(adjustedCursor, shape: shape, slop: hoverSlop)
                }) {
                    let offsetMemberBounds: [CGRect] = memberShapes.map { shape in
                        let delta = shape.resolvedFaceAnchorID.flatMap { faceTrackingOffsets[$0] } ?? .zero
                        return shape.screenBounds.offsetBy(dx: delta.width, dy: delta.height)
                    }
                    let unionBounds = offsetMemberBounds.first.map { first in
                        offsetMemberBounds.dropFirst().reduce(first) { $0.union($1) }
                    } ?? bounds
                    return .shapeGroup(
                        key: key,
                        shapeIDs: ids,
                        bounds: unionBounds
                    )
                }
            }
        }
        return nil
    }
}

// MARK: - 2. InkClose Hover Model & Panel Controller

@MainActor
private final class InkCloseHoverModel: ObservableObject {
    @Published var target: InkCloseTarget? = nil
    @Published var isHoveringButton: Bool = false
    /// Display ID bound at the moment `target` was captured so switching from Display A to Display B
    /// can never dismiss Display B's identically named annotation.
    var targetDisplayID: CGDirectDisplayID = 0
}

/// Manages the lightweight 24×24pt interactive hover-close `×` panel (`InkClosePanel`),
/// its mouse-move monitors, delayed fade-out timer, and unidirectional dismissal callbacks.
@MainActor
internal final class InkCloseHoverController {
    private let state: AppState
    private let geometry: CanvasGeometryModel
    private let panel: InteractiveOverlayPanel
    private let model = InkCloseHoverModel()

    private var isShown: Bool = false
    private var globalMouseMonitor: Any? = nil
    private var localMouseMonitor: Any? = nil
    private var hideTask: Task<Void, Never>? = nil

    internal var panelForTesting: NSPanel { panel }
    internal var activeTargetForTesting: InkCloseTarget? { model.target }
    internal var activeTargetDisplayIDForTesting: CGDirectDisplayID { model.targetDisplayID }

    internal func setActiveTargetForTesting(_ target: InkCloseTarget?, displayID: CGDirectDisplayID? = nil) {
        model.target = target
        model.targetDisplayID = target == nil ? 0 : (displayID ?? state.activeCapturedDisplayID)
    }

    internal init(state: AppState, geometry: CanvasGeometryModel, level: NSWindow.Level) {
        self.state = state
        self.geometry = geometry

        let closePanel = InteractiveOverlayPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: InkCloseHitTester.closeButtonSize,
                height: InkCloseHitTester.closeButtonSize
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DesktopCanvasPanelController.configureBasePanel(
            closePanel,
            ignoresMouseEvents: false,
            movableByBackground: false
        )
        closePanel.level = resolveOverlayWindowLevel(level)
        self.panel = closePanel

        let closeHost = NSHostingView(
            rootView: InkCloseButtonView(
                model: model,
                onHoverButton: { [weak self] hovering in
                    Task { @MainActor [weak self] in
                        self?.handleButtonHover(hovering)
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.performDismiss()
                    }
                }
            )
        )
        DesktopCanvasPanelController.attach(hostingView: closeHost, to: panel)
        SkydiveOwnWindowRegistry.shared.setWindowNumbers([panel.windowNumber], for: ObjectIdentifier(self))
    }

    deinit {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        hideTask?.cancel()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        let panelRef = panel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                panelRef.orderOut(nil)
            }
        }
    }

    internal func show() {
        isShown = true
        applyOverlaySharingType(to: panel)
        SkydiveOwnWindowRegistry.shared.setWindowNumbers([panel.windowNumber], for: ObjectIdentifier(self))
        syncMonitor()
    }

    internal func hide() {
        isShown = false
        stopMonitor()
        hideImmediately()
    }

    private func isTargetStillLiveOnDesktop(_ target: InkCloseTarget, displayID: CGDirectDisplayID) -> Bool {
        if displayID != 0 && state.activeCapturedDisplayID != 0 && displayID != state.activeCapturedDisplayID {
            return false
        }
        let matchesDisplay: (CGDirectDisplayID?) -> Bool = { itemDisplayID in
            guard displayID != 0, let itemDisplayID, itemDisplayID != 0 else { return true }
            return itemDisplayID == displayID
        }
        let shapes = state.visibleDesktopShapes.filter { matchesDisplay($0.displayID) }
        let labels = state.visibleDesktopLabels.filter { matchesDisplay($0.displayID) }
        let platters = state.visibleDesktopPlatters.filter { matchesDisplay($0.displayID) }
        switch target {
        case .label(let id, _):
            return labels.contains(where: { $0.id == id })
        case .platter(let id, _):
            return platters.contains(where: { $0.id == id })
        case .inkCluster(let key, _, _, _):
            return InkCloseHitTester.inkClusters(from: shapes).contains(where: { $0.key == key })
        case .shapeGroup(let key, let ids, _):
            let idSet = Set(ids)
            return shapes.contains(where: { idSet.contains($0.id) || InkCloseHitTester.clusterKey(for: $0) == key })
        }
    }

    internal func syncMonitor() {
        let hasTargets = isShown && (
            !state.visibleDesktopShapes.isEmpty
                || !state.visibleDesktopLabels.isEmpty
                || !state.visibleDesktopPlatters.isEmpty
        )
        if hasTargets {
            startMonitorIfNeeded()
            // Re-validate active hover target immediately on overlay or display mutations
            // so a removed or other-display item's stale `×` button never lingers.
            if let active = model.target, !isTargetStillLiveOnDesktop(active, displayID: model.targetDisplayID) {
                hideImmediately()
            }
        } else {
            stopMonitor()
            hideImmediately()
        }
    }

    private func syncOwnAuxiliaryWindow() {
        let rectCG: CGRect? = panel.isVisible ? appKitRectToCG(panel.frame) : nil
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: panel.windowNumber, screenRectCG: rectCG)],
            for: ObjectIdentifier(self)
        )
    }

    internal func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        model.isHoveringButton = false
        model.target = nil
        model.targetDisplayID = 0
        if panel.isVisible {
            panel.orderOut(nil)
            panel.alphaValue = 1.0
        }
        syncOwnAuxiliaryWindow()
    }

    internal func dismiss(_ target: InkCloseTarget) {
        let currentDisplayID = state.activeCapturedDisplayID
        guard let liveTarget = model.target,
              liveTarget == target,
              (currentDisplayID == 0 || (model.targetDisplayID != 0 && model.targetDisplayID == currentDisplayID)),
              isTargetStillLiveOnDesktop(target, displayID: model.targetDisplayID) else {
            hideImmediately()
            return
        }
        let effectiveDisplayID = model.targetDisplayID
        switch target {
        case .inkCluster(_, let ids, _, _), .shapeGroup(_, let ids, _):
            let uuidSet = Set(ids)
            let canonicalIDs = Set(
                state.drawnShapes
                    .filter { shape in
                        guard uuidSet.contains(shape.id), shape.canvasID == nil else { return false }
                        if effectiveDisplayID != 0, let sd = shape.displayID, sd != 0, sd != effectiveDisplayID {
                            return false
                        }
                        return true
                    }
                    .map { shape -> String in
                        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                            return sid
                        }
                        return shape.id.uuidString
                    }
            )
            state.removeShapes(ids: uuidSet)
            if !canonicalIDs.isEmpty {
                if let scoped = state.onShapeGroupDismissedOnDisplay {
                    scoped(canonicalIDs, effectiveDisplayID)
                } else {
                    state.onShapeGroupDismissed?(canonicalIDs)
                }
            }
        case .label(let id, _):
            _ = state.removeFloatingLabel(id: id, desktopOnly: true, displayID: effectiveDisplayID)
            if let scoped = state.onFloatingLabelDismissedOnDisplay {
                scoped(id, effectiveDisplayID)
            } else {
                state.onFloatingLabelDismissed?(id)
            }
        case .platter(let id, _):
            if let scoped = state.onGlassPlatterDismissedOnDisplay {
                scoped(id, effectiveDisplayID)
            } else {
                let primaryHeight = geometry.primaryScreenHeight
                let desktopCG = CGRect(
                    x: geometry.panelFrame.minX,
                    y: primaryHeight - geometry.panelFrame.maxY,
                    width: geometry.panelFrame.width,
                    height: geometry.panelFrame.height
                )
                _ = state.removeGlassPlatter(id: id, desktopBounds: desktopCG)
            }
        }
        hideImmediately()
    }

    private func startMonitorIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateHoverAtCurrentCursor()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.evaluateHoverAtCurrentCursor()
            }
            return event
        }
    }

    private func stopMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func evaluateHoverAtCurrentCursor() {
        guard isShown else { return }
        let shapes = state.visibleDesktopShapes
        let labels = state.visibleDesktopLabels
        let platters = state.visibleDesktopPlatters
        guard !shapes.isEmpty || !labels.isEmpty || !platters.isEmpty else {
            hideImmediately()
            return
        }
        if model.isHoveringButton {
            hideTask?.cancel()
            return
        }

        let appKitMouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? geometry.primaryScreenHeight
        let cursorCG = CGPoint(x: appKitMouse.x, y: primaryHeight - appKitMouse.y)

        let screenBoundsCG = CGRect(
            x: geometry.panelFrame.minX,
            y: primaryHeight - geometry.panelFrame.maxY,
            width: geometry.panelFrame.width,
            height: geometry.panelFrame.height
        )
        let visibleBoundsCG = CGRect(
            x: geometry.visibleFrame.minX,
            y: primaryHeight - geometry.visibleFrame.maxY,
            width: geometry.visibleFrame.width,
            height: geometry.visibleFrame.height
        )
        let platterLocalRects = platters.map { geometry.localRect(fromCG: $0.screenRect) }

        if let hit = InkCloseHitTester.hitTest(
            cursorCGPoint: cursorCG,
            shapes: shapes,
            labels: labels,
            platters: platters,
            displayBounds: screenBoundsCG,
            visibleBounds: visibleBoundsCG,
            platterLocalRects: platterLocalRects,
            activeTarget: panel.isVisible ? model.target : nil,
            faceTrackingOffsets: state.faceTrackingOffsets
        ) {
            hideTask?.cancel()
            hideTask = nil
            model.target = hit
            model.targetDisplayID = state.activeCapturedDisplayID
            let centerCG = InkCloseHitTester.closeButtonCenterCG(
                for: hit.bounds,
                displayBounds: screenBoundsCG,
                visibleBounds: visibleBoundsCG
            )
            let centerAppKit = CGPoint(x: centerCG.x, y: primaryHeight - centerCG.y)
            let sz = InkCloseHitTester.closeButtonSize
            let frame = NSRect(
                x: round(centerAppKit.x - sz * 0.5),
                y: round(centerAppKit.y - sz * 0.5),
                width: sz,
                height: sz
            )
            panel.setFrame(frame, display: true)
            if !panel.isVisible {
                panel.alphaValue = 0.0
                applyOverlaySharingType(to: panel)
                orderOverlayPanelFront(panel)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    panel.animator().alphaValue = 1.0
                }
            } else if panel.alphaValue < 0.99 {
                panel.alphaValue = 1.0
            }
            syncOwnAuxiliaryWindow()
        } else if panel.isVisible && hideTask == nil {
            scheduleHide()
        }
    }

    private func handleButtonHover(_ hovering: Bool) {
        model.isHoveringButton = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled, !self.model.isHoveringButton else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                self.panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.model.isHoveringButton else { return }
                    self.panel.orderOut(nil)
                    self.panel.alphaValue = 1.0
                    self.model.target = nil
                    self.model.targetDisplayID = 0
                    self.syncOwnAuxiliaryWindow()
                }
            })
        }
    }

    private func performDismiss() {
        guard let target = model.target else { return }
        dismiss(target)
    }
}

// MARK: - 3. InkClosePanel Hover-Reveal Close Button

private struct InkCloseButtonView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: InkCloseHoverModel
    let onHoverButton: (Bool) -> Void
    let onDismiss: () -> Void

    @State private var hovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        Button(action: onDismiss) {
            ZStack {
                Circle()
                    .fill(
                        palette.isDark
                            ? Color(white: 0.16, opacity: hovering ? 0.96 : 0.84)
                            : Color(white: 0.96, opacity: hovering ? 0.98 : 0.90)
                    )
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(hovering ? palette.primaryText : palette.secondaryText)
            }
            .frame(width: InkCloseHitTester.closeButtonSize, height: InkCloseHitTester.closeButtonSize)
            .overlay(
                Circle()
                    .strokeBorder(palette.isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 5, x: 0, y: 2)
            .scaleEffect(hovering ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
            onHoverButton(h)
        }
        .help(model.target?.tooltip ?? "擦除此图形")
    }
}
