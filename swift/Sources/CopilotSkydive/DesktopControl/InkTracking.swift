import CoreGraphics
import Foundation

/// Ink stroke, text, background, platter, selection, and close-panel domain models aligned with original Skydive (`InkTracking`).
public struct InkStroke: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let tool: InkTool
    public var points: [CGPoint]
    public let color: String?
    public let lineWidth: CGFloat
    public var targetCanvasID: String?
    public var anchorName: String?
    public var trackFace: Bool
    public var ownerPID: pid_t?

    public init(
        id: UUID = UUID(),
        tool: InkTool,
        points: [CGPoint],
        color: String? = nil,
        lineWidth: CGFloat = 4.0,
        targetCanvasID: String? = nil,
        anchorName: String? = nil,
        trackFace: Bool = false,
        ownerPID: pid_t? = nil
    ) {
        self.id = id
        self.tool = tool
        self.points = points
        self.color = color
        self.lineWidth = lineWidth
        let trimmedCanvas = targetCanvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.targetCanvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        let trimmedAnchor = anchorName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.anchorName = (trimmedAnchor?.isEmpty == false) ? trimmedAnchor : nil
        self.trackFace = trackFace
        self.ownerPID = (ownerPID ?? 0) > 0 ? ownerPID : nil
    }

    fileprivate var hasDrawnPath: Bool {
        guard let first = points.first else { return false }
        return points.dropFirst().contains { $0 != first }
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

/// Lifetime policy for `ink text1` pills:
/// - `.turnReply`: unnamed pills auto-dismissed after a content-scaled reading dwell or on the next user turn
///   (`clearDesktopInkTexts()`), preserving Issue #16.
/// - `.persistent`: explicitly named pills (`ink text1 ... id <NAME>:TEXT`) that survive across turns and never
///   auto-dismiss on dwell expiry until `clear id <NAME>`, hover-X close, idle Double-Escape, explicit user Clear All,
///   or session end.
public enum InkTextPersistence: String, Codable, Equatable, Hashable, Sendable {
    case turnReply
    case persistent
}

/// Content-scaled dwell duration policy for unnamed desktop ephemeral `ink text1` replies,
/// matching original ChatGPT Skydive's adaptive reading lifetimes (`~6s` short 1-line,
/// `~12–15s` 4–5 line list, capped at `24s` for long paragraphs).
public struct InkTextAutoDismissPolicy: Equatable, Sendable {
    public var baseDwellSeconds: Double
    public var perCharacterSeconds: Double
    public var perExtraLineSeconds: Double
    public var minDwellSeconds: Double
    public var maxDwellSeconds: Double

    public static let `default` = InkTextAutoDismissPolicy()

    public init(
        baseDwellSeconds: Double = 5.5,
        perCharacterSeconds: Double = 0.05,
        perExtraLineSeconds: Double = 1.0,
        minDwellSeconds: Double = 6.0,
        maxDwellSeconds: Double = 24.0
    ) {
        self.baseDwellSeconds = max(0.0, baseDwellSeconds)
        self.perCharacterSeconds = max(0.0, perCharacterSeconds)
        self.perExtraLineSeconds = max(0.0, perExtraLineSeconds)
        self.minDwellSeconds = max(0.01, minDwellSeconds)
        self.maxDwellSeconds = max(self.minDwellSeconds, maxDwellSeconds)
    }

    public func dwellDuration(for text: String) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return minDwellSeconds }
        let charCount = trimmed.count
        let lineCount = max(1, trimmed.split(separator: "\n", omittingEmptySubsequences: false).count)
        let extraLines = Double(max(0, lineCount - 1))
        let raw = baseDwellSeconds
            + Double(charCount) * perCharacterSeconds
            + extraLines * perExtraLineSeconds
        return min(maxDwellSeconds, max(minDwellSeconds, raw))
    }
}

public struct InkText: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var anchor: CGPoint
    public var text: String
    public var color: String?
    public var fontSize: CGFloat?
    public var backgroundEnabled: Bool
    public var backgroundColor: String?
    public var explicitBackground: Bool
    public var isStreaming: Bool
    public var targetCanvasID: String?
    public var name: String?
    public var persistence: InkTextPersistence
    public var ownerPID: pid_t?
    public var trackFace: Bool

    public var syncID: String {
        "ink_text_\(id.uuidString.prefix(8).lowercased())"
    }

    public init(
        id: UUID = UUID(),
        anchor: CGPoint,
        text: String,
        color: String? = nil,
        fontSize: CGFloat? = nil,
        backgroundEnabled: Bool = true,
        backgroundColor: String? = nil,
        explicitBackground: Bool = false,
        isStreaming: Bool = false,
        targetCanvasID: String? = nil,
        name: String? = nil,
        persistence: InkTextPersistence? = nil,
        ownerPID: pid_t? = nil,
        trackFace: Bool = false
    ) {
        self.id = id
        self.anchor = anchor
        self.text = text
        self.color = color
        self.fontSize = fontSize
        self.backgroundEnabled = backgroundEnabled
        self.backgroundColor = backgroundColor
        self.explicitBackground = explicitBackground
        self.isStreaming = isStreaming
        let trimmedCanvas = targetCanvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.targetCanvasID = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        self.name = resolvedName
        self.persistence = persistence ?? (resolvedName != nil ? .persistent : .turnReply)
        self.ownerPID = (ownerPID ?? 0) > 0 ? ownerPID : nil
        self.trackFace = trackFace
    }

    /// Estimates the picture-coordinate bounding box of this top-left anchored `ink text1` pill
    /// for overlap replacement and plain left-click dismissal hit testing.
    public func estimatedPictureBounds(in pictureSize: CGSize) -> CGRect {
        let resolvedSize = max(11.0, fontSize ?? 17.0)
        let padH: CGFloat = backgroundEnabled ? (resolvedSize >= 48.0 ? 24.0 : (resolvedSize >= 28.0 ? 18.0 : 14.0)) : 0.0
        let padV: CGFloat = backgroundEnabled ? 2.0 : 0.0
        let availableRight = max(48.0, pictureSize.width - anchor.x - 12.0)
        let maxTextWidth = max(24.0, availableRight - padH * 2.0)

        let logicalLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var totalWrappedLines = 0
        var longestLineWidth: CGFloat = 0
        for line in logicalLines {
            var lineWidth: CGFloat = 0
            for scalar in line.unicodeScalars {
                lineWidth += scalar.isASCII ? (resolvedSize * 0.60) : resolvedSize
            }
            let wrapped = max(1, Int(ceil(lineWidth / maxTextWidth)))
            totalWrappedLines += wrapped
            longestLineWidth = max(longestLineWidth, min(lineWidth, maxTextWidth))
        }
        totalWrappedLines = max(1, totalWrappedLines)

        let minWidth = max(36.0, resolvedSize * 1.5 + padH * 2.0)
        let width = min(availableRight, max(minWidth, longestLineWidth + padH * 2.0))
        let height = max(16.0, CGFloat(totalWrappedLines) * (resolvedSize * 1.25) + padV * 2.0)
        return CGRect(x: anchor.x, y: anchor.y, width: width, height: height)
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

/// Per-display isolated ink state (strokes, text1 entries, background, selection + per-display ink clipboard,
/// active tool/stroke, platter, cursor, and close panel) so ink persists independently per display.
public struct DisplayInkState: Equatable, Sendable {
    public var strokes: [InkStroke]
    public var texts: [InkText]
    public var background: InkBackground
    /// Tracks whether `ink bg off` was explicitly issued on this display.
    /// By default (`false`), `ink text1` gets an automatic fit-content pill background.
    public var bgExplicitlyOff: Bool
    public var selection: InkSelectionEdit
    public var activeTool: InkTool?
    public var activeStroke: InkStroke?
    public var platter: InkPlatter
    public var platterCursor: InkPlatterCursor
    public var closePanel: InkClosePanel
    public var bgPositionedPoint: CGPoint?
    public var selectionStartPoint: CGPoint?

    public var activeStrokeID: UUID? { activeStroke?.id }

    public init(
        strokes: [InkStroke] = [],
        texts: [InkText] = [],
        background: InkBackground = InkBackground(),
        bgExplicitlyOff: Bool = false,
        selection: InkSelectionEdit = InkSelectionEdit(),
        activeTool: InkTool? = nil,
        activeStroke: InkStroke? = nil,
        platter: InkPlatter = InkPlatter(),
        platterCursor: InkPlatterCursor = InkPlatterCursor(),
        closePanel: InkClosePanel = InkClosePanel(),
        bgPositionedPoint: CGPoint? = nil,
        selectionStartPoint: CGPoint? = nil
    ) {
        self.strokes = strokes
        self.texts = texts
        self.background = background
        self.bgExplicitlyOff = bgExplicitlyOff
        self.selection = selection
        self.activeTool = activeTool
        self.activeStroke = activeStroke
        self.platter = platter
        self.platterCursor = platterCursor
        self.closePanel = closePanel
        self.bgPositionedPoint = bgPositionedPoint
        self.selectionStartPoint = selectionStartPoint
    }
}

/// Complete 11-tool stateful Ink engine (`InkLayer`) supporting `pen`, `pen2..pen7`, `bg`, `eraser`, `selection`, `text1`
/// and enforcing all 18 original Skydive ink validation diagnostics with per-display persistence and per-display ink clipboard.
public final class InkLayer: @unchecked Sendable {
    private let lock = NSLock()
    private var _activeDisplayID: CGDirectDisplayID = 0
    private var statesByDisplay: [CGDirectDisplayID: DisplayInkState] = [:]
    /// Formal committed `ink text1` entries temporarily displaced by an overlapping in-flight streaming preview
    /// on the same display, keyed by `displayID -> streamingPreviewUUID`. Restored if the preview is cancelled,
    /// aborted, or fails before finalization; discarded once the streaming pill commits cleanly.
    private var stashedTextsByStreamingID: [CGDirectDisplayID: [UUID: [InkText]]] = [:]

    /// Active display ID (`0` default for single-display / legacy callers).
    public var activeDisplayID: CGDirectDisplayID {
        get { lock.withLock { _activeDisplayID } }
        set { lock.withLock { _activeDisplayID = newValue } }
    }

    public var strokes: [InkStroke] {
        lock.withLock { statesByDisplay[_activeDisplayID]?.strokes ?? [] }
    }

    public var texts: [InkText] {
        lock.withLock { statesByDisplay[_activeDisplayID]?.texts ?? [] }
    }

    public var background: InkBackground {
        lock.withLock { statesByDisplay[_activeDisplayID]?.background ?? InkBackground() }
    }

    public var selection: InkSelectionEdit {
        lock.withLock { statesByDisplay[_activeDisplayID]?.selection ?? InkSelectionEdit() }
    }

    public var cursor: InkPlatterCursor {
        lock.withLock { statesByDisplay[_activeDisplayID]?.platterCursor ?? InkPlatterCursor() }
    }

    public var platter: InkPlatter {
        lock.withLock { statesByDisplay[_activeDisplayID]?.platter ?? InkPlatter() }
    }

    public var closePanel: InkClosePanel {
        lock.withLock { statesByDisplay[_activeDisplayID]?.closePanel ?? InkClosePanel() }
    }

    public var activeTool: InkTool? {
        lock.withLock { statesByDisplay[_activeDisplayID]?.activeTool }
    }

    public var activeStrokeID: UUID? {
        lock.withLock { statesByDisplay[_activeDisplayID]?.activeStrokeID }
    }

    public var pictureSize: CGSize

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

    internal var hasCommittedStrokes: Bool {
        lock.withLock { statesByDisplay.values.contains { !$0.strokes.isEmpty } }
    }

    public func strokes(forDisplay displayID: CGDirectDisplayID) -> [InkStroke] {
        lock.withLock { statesByDisplay[displayID]?.strokes ?? [] }
    }

    public func texts(forDisplay displayID: CGDirectDisplayID) -> [InkText] {
        lock.withLock { statesByDisplay[displayID]?.texts ?? [] }
    }

    public func background(forDisplay displayID: CGDirectDisplayID) -> InkBackground {
        lock.withLock { statesByDisplay[displayID]?.background ?? InkBackground() }
    }

    public func selection(forDisplay displayID: CGDirectDisplayID) -> InkSelectionEdit {
        lock.withLock { statesByDisplay[displayID]?.selection ?? InkSelectionEdit() }
    }

    public func state(forDisplay displayID: CGDirectDisplayID) -> DisplayInkState {
        lock.withLock { statesByDisplay[displayID] ?? DisplayInkState() }
    }

    public func clearDisplay(_ displayID: CGDirectDisplayID) {
        lock.withLock {
            _ = statesByDisplay.removeValue(forKey: displayID)
            _ = stashedTextsByStreamingID.removeValue(forKey: displayID)
        }
    }

    /// Clears `ink text1` entries on `displayID` (or the active display when `displayID == nil` and `allDisplays == false`),
    /// or across all displays when `allDisplays == true`, preserving strokes, background, and any entries for which
    /// `shouldKeep` returns `true`. Returns the removed `InkText` entries.
    @discardableResult
    public func clearTexts(
        forDisplay displayID: CGDirectDisplayID? = nil,
        allDisplays: Bool = false,
        keeping shouldKeep: ((InkText) -> Bool)? = nil
    ) -> [InkText] {
        lock.withLock {
            let targetDisplays: [CGDirectDisplayID] = allDisplays
                ? Array(Set(statesByDisplay.keys).union(stashedTextsByStreamingID.keys))
                : [displayID ?? _activeDisplayID]
            var removed: [InkText] = []
            for targetDisplay in targetDisplays {
                if var stashMap = stashedTextsByStreamingID[targetDisplay] {
                    if let shouldKeep {
                        for (streamID, stashed) in stashMap {
                            let keptStashed = stashed.filter(shouldKeep)
                            if keptStashed.isEmpty {
                                stashMap.removeValue(forKey: streamID)
                            } else {
                                stashMap[streamID] = keptStashed
                            }
                        }
                        stashedTextsByStreamingID[targetDisplay] = stashMap.isEmpty ? nil : stashMap
                    } else {
                        stashedTextsByStreamingID.removeValue(forKey: targetDisplay)
                    }
                }
                guard var state = statesByDisplay[targetDisplay], !state.texts.isEmpty else {
                    continue
                }
                var kept: [InkText] = []
                var removedOnDisplay = false
                for entry in state.texts {
                    if let shouldKeep, shouldKeep(entry) {
                        kept.append(entry)
                    } else {
                        removed.append(entry)
                        removedOnDisplay = true
                        stashedTextsByStreamingID[targetDisplay]?.removeValue(forKey: entry.id)
                    }
                }
                if removedOnDisplay {
                    state.texts = kept
                    statesByDisplay[targetDisplay] = state
                }
            }
            return removed
        }
    }

    /// Removes ink strokes on `displayID` (or the active display when `displayID == nil` and `allDisplays == false`),
    /// or across all displays when `allDisplays == true`, for which `shouldRemove` returns `true`.
    /// Also clears any matching in-progress `activeStroke` and drops removed IDs from `selection.selectedStrokeIDs`.
    @discardableResult
    public func removeStrokes(
        forDisplay displayID: CGDirectDisplayID? = nil,
        allDisplays: Bool = false,
        where shouldRemove: (InkStroke) -> Bool
    ) -> [InkStroke] {
        lock.withLock {
            let targetDisplays: [CGDirectDisplayID] = allDisplays
                ? Array(statesByDisplay.keys)
                : [displayID ?? _activeDisplayID]
            var removed: [InkStroke] = []
            for targetDisplay in targetDisplays {
                guard var state = statesByDisplay[targetDisplay] else { continue }
                var removedUUIDs = Set<UUID>()
                var kept: [InkStroke] = []
                var mutated = false
                for stroke in state.strokes {
                    if shouldRemove(stroke) {
                        removed.append(stroke)
                        removedUUIDs.insert(stroke.id)
                        mutated = true
                    } else {
                        kept.append(stroke)
                    }
                }
                if let active = state.activeStroke, shouldRemove(active) {
                    removed.append(active)
                    removedUUIDs.insert(active.id)
                    state.activeStroke = nil
                    if state.activeTool == active.tool {
                        state.activeTool = nil
                    }
                    if state.platterCursor.activeTool == active.tool {
                        state.platterCursor.activeTool = nil
                    }
                    mutated = true
                }
                if mutated {
                    state.strokes = kept
                    state.selection.selectedStrokeIDs.subtract(removedUUIDs)
                    statesByDisplay[targetDisplay] = state
                }
            }
            return removed
        }
    }

    /// Plain left-click hit test: dismisses the topmost `ink text1` entry on the active display
    /// whose estimated pill bounds (expanded by `tolerance`) contain `point` in picture coordinates.
    /// Entries for which `shouldSkip` returns `true` (e.g. canvas-scoped entries) are skipped.
    /// Returns the dismissed `InkText`, or `nil` if nothing was hit.
    @discardableResult
    public func dismissTextAt(
        point: CGPoint,
        tolerance: CGFloat = 8.0,
        excluding shouldSkip: ((InkText) -> Bool)? = nil
    ) -> InkText? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return lock.withLock {
            guard var state = statesByDisplay[_activeDisplayID], !state.texts.isEmpty else {
                return nil
            }
            for idx in stride(from: state.texts.count - 1, through: 0, by: -1) {
                let entry = state.texts[idx]
                if let shouldSkip, shouldSkip(entry) {
                    continue
                }
                let hitRect = entry.estimatedPictureBounds(in: pictureSize).insetBy(dx: -tolerance, dy: -tolerance)
                if hitRect.contains(point) {
                    let removed = state.texts.remove(at: idx)
                    statesByDisplay[_activeDisplayID] = state
                    return removed
                }
            }
            return nil
        }
    }

    /// Removes any ink stroke matching a synced `DrawnShape` ID (`ink_<8-char-uuid-prefix>`) or full stroke UUID.
    /// When `desktopOnly == true`, skips canvas-scoped strokes and only searches `targetDisplayID ?? _activeDisplayID`.
    @discardableResult
    public func removeStroke(
        matchingSyncID syncID: String,
        desktopOnly: Bool = false,
        forDisplay targetDisplayID: CGDirectDisplayID? = nil
    ) -> Bool {
        let normalized = syncID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.hasPrefix("ink_text_") else { return false }
        return lock.withLock {
            func matches(_ stroke: InkStroke) -> Bool {
                if desktopOnly && stroke.targetCanvasID != nil { return false }
                let uuidLower = stroke.id.uuidString.lowercased()
                return "ink_\(uuidLower.prefix(8))" == normalized || uuidLower == normalized
            }
            func removeFromDisplay(_ displayID: CGDirectDisplayID) -> Bool {
                guard var state = statesByDisplay[displayID] else { return false }
                var removedUUIDs = Set<UUID>()
                state.strokes.removeAll { stroke in
                    if matches(stroke) {
                        removedUUIDs.insert(stroke.id)
                        return true
                    }
                    return false
                }
                if let active = state.activeStroke, matches(active) {
                    removedUUIDs.insert(active.id)
                    state.activeStroke = nil
                    if state.activeTool != .bg && state.activeTool != .selection && state.activeTool != .eraser {
                        state.activeTool = nil
                    }
                }
                guard !removedUUIDs.isEmpty else { return false }
                state.selection.selectedStrokeIDs.subtract(removedUUIDs)
                statesByDisplay[displayID] = state
                return true
            }
            let primaryDisplay = (targetDisplayID ?? 0) != 0 ? targetDisplayID! : _activeDisplayID
            if removeFromDisplay(primaryDisplay) {
                return true
            }
            guard !desktopOnly && targetDisplayID == nil else { return false }
            var removedAny = false
            for displayID in Array(statesByDisplay.keys) where displayID != primaryDisplay {
                if removeFromDisplay(displayID) {
                    removedAny = true
                }
            }
            return removedAny
        }
    }

    /// Strictly target-scoped removal of named persistent `ink text1` entries (`clear id <NAME> [canvas <CID>]`).
    /// Never resets strokes, never falls back to other displays/canvases, and never deletes unnamed pills.
    @discardableResult
    public func removeText(
        named rawName: String,
        forDisplay displayID: CGDirectDisplayID? = nil,
        canvasID: String? = nil,
        ownerPID: pid_t? = nil
    ) -> [InkText] {
        let normalizedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedName.isEmpty else { return [] }
        let normalizedCanvas: String? = {
            guard let trimmed = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()
        let activePID: pid_t? = (ownerPID ?? 0) > 0 ? ownerPID : nil

        return lock.withLock {
            let targetDisplays: [CGDirectDisplayID] = (normalizedCanvas != nil)
                ? Array(statesByDisplay.keys)
                : [displayID ?? _activeDisplayID]
            var removed: [InkText] = []
            for targetDisplay in targetDisplays {
                guard var state = statesByDisplay[targetDisplay], !state.texts.isEmpty else {
                    continue
                }
                var kept: [InkText] = []
                var mutated = false
                for entry in state.texts {
                    let matchesTarget: Bool
                    if let cid = normalizedCanvas {
                        matchesTarget = (entry.targetCanvasID?.lowercased() == cid) && (entry.name == normalizedName)
                    } else {
                        let pidMatches = (activePID == nil) || (entry.ownerPID == nil) || (entry.ownerPID == activePID)
                        matchesTarget = (entry.targetCanvasID == nil) && (entry.name == normalizedName) && pidMatches
                    }
                    if matchesTarget {
                        removed.append(entry)
                        mutated = true
                        stashedTextsByStreamingID[targetDisplay]?.removeValue(forKey: entry.id)
                    } else {
                        kept.append(entry)
                    }
                }
                if mutated {
                    state.texts = kept
                    statesByDisplay[targetDisplay] = state
                }
            }
            return removed
        }
    }

    /// Strictly target-scoped removal of named `ink pen` strokes (`clear id <NAME> [canvas <CID>]`).
    /// Never resets unrelated strokes or texts and never falls back across displays or canvases.
    @discardableResult
    public func removeStrokes(
        named rawName: String,
        forDisplay displayID: CGDirectDisplayID? = nil,
        canvasID: String? = nil,
        ownerPID: pid_t? = nil
    ) -> [InkStroke] {
        let normalizedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedName.isEmpty else { return [] }
        let normalizedCanvas: String? = {
            guard let trimmed = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()
        let activePID: pid_t? = (ownerPID ?? 0) > 0 ? ownerPID : nil
        return removeStrokes(
            forDisplay: normalizedCanvas == nil ? (displayID ?? _activeDisplayID) : nil,
            allDisplays: normalizedCanvas != nil
        ) { stroke in
            guard stroke.anchorName == normalizedName else { return false }
            if let cid = normalizedCanvas {
                return stroke.targetCanvasID?.lowercased() == cid
            }
            let pidMatches = (activePID == nil) || (stroke.ownerPID == nil) || (stroke.ownerPID == activePID)
            return stroke.targetCanvasID == nil && pidMatches
        }
    }

    /// Translates any ink stroke matching `syncID` (`ink_<8-char-uuid-prefix>`) on `displayID` (or active display)
    /// by `delta` in picture coordinates, clamped inside `pictureSize`. Returns the applied delta or `nil` on miss.
    @discardableResult
    public func translateStroke(
        matchingSyncID syncID: String,
        delta: CGPoint,
        forDisplay displayID: CGDirectDisplayID? = nil
    ) -> CGPoint? {
        let normalized = syncID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.hasPrefix("ink_text_"), delta.x.isFinite, delta.y.isFinite else {
            return nil
        }
        return lock.withLock {
            let targetDisplay = displayID ?? _activeDisplayID
            guard var state = statesByDisplay[targetDisplay],
                  let idx = state.strokes.firstIndex(where: {
                      let uuidLower = $0.id.uuidString.lowercased()
                      return "ink_\(uuidLower.prefix(8))" == normalized || uuidLower == normalized
                  }) else {
                return nil
            }
            let bounds = state.strokes[idx].boundingRect
            let maxW = max(1.0, pictureSize.width)
            let maxH = max(1.0, pictureSize.height)
            let clampedDX = min(max(-bounds.minX, delta.x), max(0, maxW - bounds.maxX))
            let clampedDY = min(max(-bounds.minY, delta.y), max(0, maxH - bounds.maxY))
            if abs(clampedDX) < 1e-4 && abs(clampedDY) < 1e-4 {
                return .zero
            }
            state.strokes[idx].points = state.strokes[idx].points.map {
                CGPoint(x: $0.x + clampedDX, y: $0.y + clampedDY)
            }
            statesByDisplay[targetDisplay] = state
            return CGPoint(x: clampedDX, y: clampedDY)
        }
    }

    /// Removes any `ink text1` entry matching a synced `FloatingLabel` ID (`ink_text_<8-char-uuid-prefix>`).
    /// When `desktopOnly == true`, only removes desktop-scoped entries on `targetDisplayID ?? _activeDisplayID`.
    @discardableResult
    public func removeText(
        matchingSyncID syncID: String,
        desktopOnly: Bool = false,
        forDisplay targetDisplayID: CGDirectDisplayID? = nil
    ) -> Bool {
        let normalized = syncID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("ink_text_") else { return false }
        return lock.withLock {
            func removeFromDisplay(_ displayID: CGDirectDisplayID) -> Bool {
                guard var state = statesByDisplay[displayID] else { return false }
                let before = state.texts.count
                state.texts.removeAll { entry in
                    if desktopOnly && entry.targetCanvasID != nil { return false }
                    let matched = "ink_text_\(entry.id.uuidString.prefix(8).lowercased())" == normalized
                    if matched {
                        stashedTextsByStreamingID[displayID]?.removeValue(forKey: entry.id)
                    }
                    return matched
                }
                guard state.texts.count != before else { return false }
                statesByDisplay[displayID] = state
                return true
            }
            let primaryDisplay = (targetDisplayID ?? 0) != 0 ? targetDisplayID! : _activeDisplayID
            if removeFromDisplay(primaryDisplay) {
                return true
            }
            guard !desktopOnly && targetDisplayID == nil else { return false }
            var removedAny = false
            for displayID in Array(statesByDisplay.keys) where displayID != primaryDisplay {
                if removeFromDisplay(displayID) {
                    removedAny = true
                }
            }
            return removedAny
        }
    }

    /// Updates the picture-space anchor of any `ink text1` entry matching a synced `FloatingLabel` ID
    /// (`ink_text_<8-char-uuid-prefix>`). Searches the active display first, then falls back to other displays.
    @discardableResult
    public func updateTextAnchor(matchingSyncID syncID: String, anchor: CGPoint) -> Bool {
        let normalized = syncID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("ink_text_"), anchor.x.isFinite, anchor.y.isFinite else {
            return false
        }
        return lock.withLock {
            func updateInDisplay(_ displayID: CGDirectDisplayID) -> Bool {
                guard var state = statesByDisplay[displayID] else { return false }
                guard let idx = state.texts.firstIndex(where: {
                    "ink_text_\($0.id.uuidString.prefix(8).lowercased())" == normalized
                }) else {
                    return false
                }
                state.texts[idx].anchor = anchor
                statesByDisplay[displayID] = state
                return true
            }
            if updateInDisplay(_activeDisplayID) {
                return true
            }
            for displayID in Array(statesByDisplay.keys) where displayID != _activeDisplayID {
                if updateInDisplay(displayID) {
                    return true
                }
            }
            return false
        }
    }

    public func allDisplayIDsWithInk() -> [CGDirectDisplayID] {
        lock.withLock {
            statesByDisplay.compactMap { displayID, state -> CGDirectDisplayID? in
                guard displayID != 0,
                      !state.strokes.isEmpty || !state.texts.isEmpty || state.background.isOn else {
                    return nil
                }
                return displayID
            }
            .sorted()
        }
    }

    /// Resets ink state on the currently active display without touching other displays.
    public func reset() {
        lock.withLock {
            _ = statesByDisplay.removeValue(forKey: _activeDisplayID)
            _ = stashedTextsByStreamingID.removeValue(forKey: _activeDisplayID)
        }
    }

    /// Resets ink state across all displays.
    public func resetAll() {
        lock.withLock {
            statesByDisplay.removeAll()
            stashedTextsByStreamingID.removeAll()
        }
    }

    /// Returns `true` when any display contains desktop-scoped strokes/texts (outside `preservingCanvasIDs`)
    /// or an active ink tool gesture / transient positioning state.
    public func hasDesktopInkOrActiveTools(preservingCanvasIDs activeCanvasIDs: Set<String>) -> Bool {
        let normalizedCanvases = Set(
            activeCanvasIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        func isPreservedCanvas(_ cid: String?) -> Bool {
            guard let key = cid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !key.isEmpty else {
                return false
            }
            return normalizedCanvases.contains(key)
        }
        return lock.withLock {
            for state in statesByDisplay.values {
                if state.strokes.contains(where: { !isPreservedCanvas($0.targetCanvasID) }) {
                    return true
                }
                if state.texts.contains(where: { !isPreservedCanvas($0.targetCanvasID) }) {
                    return true
                }
                if state.activeTool != nil
                    || state.activeStroke != nil
                    || state.bgPositionedPoint != nil
                    || state.selectionStartPoint != nil
                    || state.selection.selectionRect != nil
                    || state.platterCursor.activeTool != nil
                    || state.background.isOn
                    || state.bgExplicitlyOff {
                    return true
                }
            }
            return false
        }
    }

    /// Clears all desktop-scoped ink strokes, texts, stashed streaming previews, desktop clipboard strokes,
    /// and resets active ink tool state across all displays, while preserving strokes and texts bound to
    /// open standalone floating canvases (`preservingCanvasIDs`).
    @discardableResult
    public func clearDesktopInkAndResetTools(
        preservingCanvasIDs activeCanvasIDs: Set<String>
    ) -> (removedStrokeCount: Int, removedTexts: [InkText], didResetTool: Bool) {
        let normalizedCanvases = Set(
            activeCanvasIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        func isPreservedCanvas(_ cid: String?) -> Bool {
            guard let key = cid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !key.isEmpty else {
                return false
            }
            return normalizedCanvases.contains(key)
        }

        return lock.withLock {
            var removedStrokeCount = 0
            var removedTexts: [InkText] = []
            var didResetTool = false

            for displayID in Array(stashedTextsByStreamingID.keys) {
                guard var stashMap = stashedTextsByStreamingID[displayID] else { continue }
                for (streamID, stashed) in stashMap {
                    let keptStashed = stashed.filter { isPreservedCanvas($0.targetCanvasID) }
                    if keptStashed.isEmpty {
                        stashMap.removeValue(forKey: streamID)
                    } else {
                        stashMap[streamID] = keptStashed
                    }
                }
                if stashMap.isEmpty {
                    stashedTextsByStreamingID.removeValue(forKey: displayID)
                } else {
                    stashedTextsByStreamingID[displayID] = stashMap
                }
            }

            for displayID in Array(statesByDisplay.keys) {
                guard var state = statesByDisplay[displayID] else { continue }

                var keptStrokes: [InkStroke] = []
                for stroke in state.strokes {
                    if isPreservedCanvas(stroke.targetCanvasID) {
                        keptStrokes.append(stroke)
                    } else {
                        removedStrokeCount += 1
                    }
                }

                if let active = state.activeStroke {
                    didResetTool = true
                    if isPreservedCanvas(active.targetCanvasID) {
                        if active.hasDrawnPath {
                            keptStrokes.append(active)
                        }
                    } else {
                        removedStrokeCount += 1
                    }
                }
                if state.activeTool != nil
                    || state.bgPositionedPoint != nil
                    || state.selectionStartPoint != nil
                    || state.selection.selectionRect != nil
                    || state.platterCursor.activeTool != nil
                    || state.background.isOn
                    || state.bgExplicitlyOff {
                    didResetTool = true
                }

                var keptTexts: [InkText] = []
                for entry in state.texts {
                    if isPreservedCanvas(entry.targetCanvasID) {
                        keptTexts.append(entry)
                    } else {
                        removedTexts.append(entry)
                        stashedTextsByStreamingID[displayID]?.removeValue(forKey: entry.id)
                    }
                }

                let keptClipboard = state.selection.clipboardStrokes.filter { isPreservedCanvas($0.targetCanvasID) }
                let survivingIDs = Set(keptStrokes.map(\.id))

                state.strokes = keptStrokes
                state.texts = keptTexts
                state.background = InkBackground()
                state.bgExplicitlyOff = false
                state.selection = InkSelectionEdit(
                    selectedStrokeIDs: state.selection.selectedStrokeIDs.intersection(survivingIDs),
                    clipboardStrokes: keptClipboard,
                    selectionRect: nil
                )
                state.activeTool = nil
                state.activeStroke = nil
                state.platterCursor = InkPlatterCursor()
                state.closePanel = InkClosePanel()
                state.bgPositionedPoint = nil
                state.selectionStartPoint = nil

                if state.strokes.isEmpty && state.texts.isEmpty && state.selection.clipboardStrokes.isEmpty {
                    statesByDisplay.removeValue(forKey: displayID)
                } else {
                    statesByDisplay[displayID] = state
                }
            }

            return (removedStrokeCount, removedTexts, didResetTool)
        }
    }

    /// Migrates all ink strokes and `ink text1` entries bound to `canvasID` from `oldFrame` to `newFrame`,
    /// moving them to `targetDisplayID` when dragged across displays so canvas ink stays attached.
    public func migrateCanvasInk(
        canvasID rawID: String,
        fromFrame oldFrame: CGRect,
        toFrame newFrame: CGRect,
        toDisplayID targetDisplayID: CGDirectDisplayID
    ) {
        let key = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty,
              oldFrame.width > 0, oldFrame.height > 0,
              newFrame.width > 0, newFrame.height > 0 else {
            return
        }
        func remap(_ point: CGPoint) -> CGPoint {
            let nx = (point.x - oldFrame.minX) / oldFrame.width
            let ny = (point.y - oldFrame.minY) / oldFrame.height
            return CGPoint(
                x: newFrame.minX + nx * newFrame.width,
                y: newFrame.minY + ny * newFrame.height
            )
        }
        lock.withLock {
            var movedStrokes: [InkStroke] = []
            var movedTexts: [InkText] = []
            var movedGestures: [(stroke: InkStroke, cursor: InkPlatterCursor)] = []
            for sourceDisplayID in Array(statesByDisplay.keys) {
                guard var state = statesByDisplay[sourceDisplayID] else { continue }
                let movingAcrossDisplays = (targetDisplayID != 0 && sourceDisplayID != targetDisplayID)
                var mutated = false
                var removedStrokeIDs = Set<UUID>()

                // Move the unfinished path with its canvas. Install it after the scan so
                // visiting the destination later cannot transform the same points twice.
                if var stroke = state.activeStroke, stroke.targetCanvasID == key {
                    stroke.points = stroke.points.map(remap)
                    let cursor = InkPlatterCursor(position: remap(state.platterCursor.position), activeTool: stroke.tool)
                    if movingAcrossDisplays {
                        movedGestures.append((stroke, cursor))
                        state.activeStroke = nil
                        state.activeTool = nil
                        state.platterCursor = InkPlatterCursor()
                        if stroke.tool == .bg { state.bgPositionedPoint = nil }
                    } else {
                        state.activeStroke = stroke
                        state.platterCursor = cursor
                        if stroke.tool == .bg { state.bgPositionedPoint = cursor.position }
                    }
                    mutated = true
                }

                if movingAcrossDisplays {
                    var keptStrokes: [InkStroke] = []
                    for var stroke in state.strokes {
                        if stroke.targetCanvasID?.lowercased() == key {
                            stroke.points = stroke.points.map(remap)
                            movedStrokes.append(stroke)
                            removedStrokeIDs.insert(stroke.id)
                            mutated = true
                        } else {
                            keptStrokes.append(stroke)
                        }
                    }
                    state.strokes = keptStrokes
                    if !removedStrokeIDs.isEmpty {
                        state.selection.selectedStrokeIDs.subtract(removedStrokeIDs)
                    }
                    var keptTexts: [InkText] = []
                    for var text in state.texts {
                        if text.targetCanvasID?.lowercased() == key {
                            text.anchor = remap(text.anchor)
                            movedTexts.append(text)
                            mutated = true
                        } else {
                            keptTexts.append(text)
                        }
                    }
                    state.texts = keptTexts
                } else {
                    for i in state.strokes.indices where state.strokes[i].targetCanvasID?.lowercased() == key {
                        state.strokes[i].points = state.strokes[i].points.map(remap)
                        mutated = true
                    }
                    for i in state.texts.indices where state.texts[i].targetCanvasID?.lowercased() == key {
                        state.texts[i].anchor = remap(state.texts[i].anchor)
                        mutated = true
                    }
                }
                if mutated {
                    statesByDisplay[sourceDisplayID] = state
                }
            }
            if !movedStrokes.isEmpty || !movedTexts.isEmpty || !movedGestures.isEmpty {
                var dest = statesByDisplay[targetDisplayID] ?? DisplayInkState()
                dest.strokes.append(contentsOf: movedStrokes)
                dest.texts.append(contentsOf: movedTexts)
                for (stroke, cursor) in movedGestures {
                    // A display owns one tool. Do not splice into or overwrite a local gesture.
                    guard dest.activeTool == nil else {
                        if stroke.hasDrawnPath { dest.strokes.append(stroke) }
                        continue
                    }
                    dest.activeStroke = stroke
                    dest.activeTool = stroke.tool
                    dest.platterCursor = cursor
                    if stroke.tool == .bg { dest.bgPositionedPoint = cursor.position }
                }
                statesByDisplay[targetDisplayID] = dest
            }
        }
    }

    /// Cancels any dangling unclosed interactive ink tool gesture (`pen`/`bg`/`eraser`/`selection` down)
    /// across all displays without disturbing already-committed strokes, texts, or background settings.
    /// Returns whether a gesture was interrupted, including one on a non-current display.
    @discardableResult
    public func cancelActiveTools() -> Bool {
        lock.withLock {
            var cancelled = false
            for displayID in Array(statesByDisplay.keys) {
                guard var state = statesByDisplay[displayID] else { continue }
                let hadGesture = state.activeTool != nil || state.activeStroke != nil || state.selectionStartPoint != nil
                guard hadGesture || state.bgPositionedPoint != nil || state.selection.selectionRect != nil else { continue }
                // Position-only moves and completed selections also leave transient state,
                // but clearing that state alone must not produce a drawing interruption notice.
                cancelled = cancelled || hadGesture
                if let stroke = state.activeStroke, stroke.hasDrawnPath {
                    state.strokes.append(stroke)
                }
                state.activeTool = nil
                state.activeStroke = nil
                state.bgPositionedPoint = nil
                state.selectionStartPoint = nil
                state.selection.selectionRect = nil
                state.platterCursor.activeTool = nil
                statesByDisplay[displayID] = state
            }
            return cancelled
        }
    }

    public func execute(
        _ cmd: InkCommand,
        canvasFrames: [CGRect] = [],
        targetCanvasID: String? = nil,
        ownerPID: pid_t? = nil,
        resolvePasteCanvasID: (([CGPoint]) -> String?)? = nil
    ) throws -> String {
        if let speed = cmd.speed {
            _ = try InkPlayback.validateSpeed(speed)
        }
        return try lock.withLock {
            let displayID = _activeDisplayID
            var state = statesByDisplay[displayID] ?? DisplayInkState()
            let output: String
            switch cmd.tool {
            case .bg:
                output = try handleBackground(cmd, state: &state, targetCanvasID: targetCanvasID)
            case .text1:
                output = try handleText1(
                    cmd,
                    state: &state,
                    canvasFrames: canvasFrames,
                    targetCanvasID: targetCanvasID,
                    ownerPID: ownerPID
                )
            case .selection:
                output = try handleSelection(
                    cmd,
                    state: &state,
                    targetCanvasID: targetCanvasID,
                    resolvePasteCanvasID: resolvePasteCanvasID
                )
            case .eraser:
                output = try handleEraser(cmd, state: &state)
            case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7:
                output = try handlePen(cmd, state: &state, targetCanvasID: targetCanvasID, ownerPID: ownerPID)
            }
            statesByDisplay[displayID] = state
            return output
        }
    }

    private func handleBackground(_ cmd: InkCommand, state: inout DisplayInkState, targetCanvasID: String? = nil) throws -> String {
        switch cmd.gesture {
        case .on:
            state.background = InkBackground(isOn: true, color: cmd.color)
            state.bgExplicitlyOff = false
            return "Ink background turned on\(cmd.color.map { " (\($0))" } ?? "")."
        case .off:
            guard cmd.color == nil, cmd.points.isEmpty else {
                throw DesktopControlError.bgOffTakesNoArguments
            }
            state.background = InkBackground(isOn: false, color: nil)
            state.bgExplicitlyOff = true
            return "Ink background turned off."
        case .move:
            guard cmd.color == nil, cmd.size == nil, !cmd.points.isEmpty else {
                throw DesktopControlError.invalidBgMove
            }
            let base = state.activeStroke?.points.last ?? state.bgPositionedPoint ?? state.platterCursor.position
            let cgPoints = try resolvePoints(cmd.points, startingFrom: base)
            let last = cgPoints.last!
            if state.activeTool == .bg, var stroke = state.activeStroke {
                stroke.points.append(contentsOf: cgPoints)
                state.activeStroke = stroke
            }
            state.bgPositionedPoint = last
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .bg)
            return "Ink bg moved to (\(Int(last.x)),\(Int(last.y)))."
        case .down:
            let points: [CGPoint]
            if cmd.points.isEmpty {
                guard let start = state.bgPositionedPoint else {
                    throw DesktopControlError.positionBgBeforeDown
                }
                points = [start]
            } else if cmd.points[0].isAbsolute {
                points = try resolvePoints(cmd.points, startingFrom: nil)
            } else {
                guard let base = state.bgPositionedPoint else {
                    throw DesktopControlError.positionBgBeforeDown
                }
                points = [base] + (try resolvePoints(cmd.points, startingFrom: base))
            }
            let first = points[0]
            let last = points.last!
            state.activeTool = .bg
            state.activeStroke = InkStroke(
                tool: .bg,
                points: points,
                color: cmd.color,
                lineWidth: CGFloat(cmd.size ?? 18.0),
                targetCanvasID: targetCanvasID
            )
            state.bgPositionedPoint = last
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .bg)
            return "Ink bg down at (\(Int(first.x)),\(Int(first.y)))."
        case .up:
            guard cmd.points.isEmpty else {
                throw DesktopControlError.bgUpTakesNoArguments
            }
            guard state.activeTool == .bg, let stroke = state.activeStroke else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            state.strokes.append(stroke)
            state.activeStroke = nil
            state.activeTool = nil
            state.platterCursor.activeTool = nil
            return "Ink bg lifted."
        default:
            throw DesktopControlError.invalidBgAction
        }
    }

    private func resolveText1Background(
        color: String?,
        state: DisplayInkState
    ) -> (enabled: Bool, color: String?, explicit: Bool) {
        let defaultPillColor = AnswerStyleResolver.backingTone(for: color) == .lightHighContrast
            ? "white"
            : "black"
        if state.background.isOn {
            return (true, state.background.color ?? defaultPillColor, state.background.color != nil)
        } else if state.bgExplicitlyOff {
            return (false, nil, false)
        } else {
            return (true, defaultPillColor, false)
        }
    }

    /// Starts or incrementally updates a live-streaming `ink text1` overlay in place while preserving
    /// its canonical `UUID` so `DesktopOverlayProjector` and `InkTextPillAnimation` append smoothly
    /// without restarting the 265ms entrance animation or creating duplicates.
    /// Any overlapping formal committed label is stashed rather than permanently deleted so aborting or
    /// failing the preview before newline restores the prior formal label cleanly.
    @discardableResult
    public func beginOrUpdateStreamingText1(
        id: UUID,
        point: SkydiveAppEvent.Point,
        text: String,
        color: String?,
        size: Double?,
        canvasFrames: [CGRect] = [],
        targetCanvasID: String? = nil,
        name: String? = nil,
        ownerPID: pid_t? = nil,
        trackFace: Bool = false
    ) throws -> InkText {
        return try lock.withLock {
            let displayID = _activeDisplayID
            var state = statesByDisplay[displayID] ?? DisplayInkState()
            let anchor = try validatePoint(point)
            let bg = resolveText1Background(color: color, state: state)
            let pinnedOwnerPID: pid_t? = (targetCanvasID == nil) ? ownerPID : nil
            let entry = InkText(
                id: id,
                anchor: anchor,
                text: text,
                color: color,
                fontSize: size.map { CGFloat($0) },
                backgroundEnabled: bg.enabled,
                backgroundColor: bg.color,
                explicitBackground: bg.explicit,
                isStreaming: true,
                targetCanvasID: targetCanvasID,
                name: name,
                ownerPID: pinnedOwnerPID,
                trackFace: trackFace
            )
            let newBounds = entry.estimatedPictureBounds(in: pictureSize)
            let newCanvasIndex = canvasFrames.lastIndex { $0.contains(entry.anchor) }
            var stashed = stashedTextsByStreamingID[displayID]?[id] ?? []
            state.texts.removeAll { existing in
                guard existing.id != id else { return false }
                let sameScope: Bool
                if existing.targetCanvasID != nil || entry.targetCanvasID != nil {
                    sameScope = existing.targetCanvasID == entry.targetCanvasID
                } else {
                    let existingCanvasIndex = canvasFrames.lastIndex { $0.contains(existing.anchor) }
                    sameScope = existingCanvasIndex == newCanvasIndex
                }
                guard sameScope else { return false }

                let samePersistentKey: Bool = {
                    guard let entryName = entry.name, let existingName = existing.name, entryName == existingName else {
                        return false
                    }
                    if entry.targetCanvasID != nil {
                        return true
                    }
                    return existing.ownerPID == entry.ownerPID
                }()

                if samePersistentKey {
                    if !existing.isStreaming && !stashed.contains(where: { $0.id == existing.id }) {
                        stashed.append(existing)
                    }
                    return true
                }

                // Never displace another persistent named pill via bounding-box overlap.
                if existing.persistence == .persistent {
                    return false
                }

                guard existing.estimatedPictureBounds(in: pictureSize).intersects(newBounds) else {
                    return false
                }
                if !existing.isStreaming && !stashed.contains(where: { $0.id == existing.id }) {
                    stashed.append(existing)
                }
                return true
            }
            if !stashed.isEmpty {
                stashedTextsByStreamingID[displayID, default: [:]][id] = stashed
            }
            if let idx = state.texts.firstIndex(where: { $0.id == id }) {
                state.texts[idx] = entry
            } else {
                state.texts.append(entry)
            }
            statesByDisplay[displayID] = state
            return entry
        }
    }

    private func restoreStashedFormalTextsLocked(
        forStreamingID id: UUID,
        displayID: CGDirectDisplayID,
        state: inout DisplayInkState
    ) {
        guard let stashed = stashedTextsByStreamingID[displayID]?.removeValue(forKey: id),
              !stashed.isEmpty else {
            return
        }
        if stashedTextsByStreamingID[displayID]?.isEmpty == true {
            stashedTextsByStreamingID.removeValue(forKey: displayID)
        }
        for prior in stashed {
            if !state.texts.contains(where: { $0.id == prior.id }) {
                state.texts.append(prior)
            }
        }
    }

    /// Finalizes a previously started streaming `ink text1` entry in place on newline/completion
    /// without allocating a second pill or losing its stable overlay identity.
    /// If finalization throws, the streaming preview is removed and any stashed formal labels are restored.
    public func finalizeStreamingText1(
        id: UUID,
        command cmd: InkCommand,
        canvasFrames: [CGRect] = [],
        targetCanvasID: String? = nil,
        ownerPID: pid_t? = nil
    ) throws -> String {
        guard cmd.tool == .text1 else {
            return try execute(cmd, canvasFrames: canvasFrames, targetCanvasID: targetCanvasID, ownerPID: ownerPID)
        }
        if let speed = cmd.speed {
            _ = try InkPlayback.validateSpeed(speed)
        }
        return try lock.withLock {
            let displayID = _activeDisplayID
            var state = statesByDisplay[displayID] ?? DisplayInkState()
            do {
                let output = try handleText1(
                    cmd,
                    state: &state,
                    canvasFrames: canvasFrames,
                    existingID: id,
                    targetCanvasID: targetCanvasID,
                    ownerPID: ownerPID
                )
                stashedTextsByStreamingID[displayID]?.removeValue(forKey: id)
                if stashedTextsByStreamingID[displayID]?.isEmpty == true {
                    stashedTextsByStreamingID.removeValue(forKey: displayID)
                }
                statesByDisplay[displayID] = state
                return output
            } catch {
                state.texts.removeAll { $0.id == id && $0.isStreaming }
                restoreStashedFormalTextsLocked(forStreamingID: id, displayID: displayID, state: &state)
                statesByDisplay[displayID] = state
                throw error
            }
        }
    }

    /// Removes a specific unfinalized streaming `ink text1` preview (`isStreaming == true`)
    /// and restores any overlapping formal labels stashed when that preview began.
    @discardableResult
    public func cancelStreamingText1(id: UUID) -> Bool {
        lock.withLock {
            func removeFromDisplay(_ displayID: CGDirectDisplayID) -> Bool {
                guard var state = statesByDisplay[displayID] else { return false }
                let before = state.texts.count
                state.texts.removeAll { $0.id == id && $0.isStreaming }
                let hadStash = stashedTextsByStreamingID[displayID]?[id] != nil
                guard state.texts.count != before || hadStash else { return false }
                restoreStashedFormalTextsLocked(forStreamingID: id, displayID: displayID, state: &state)
                statesByDisplay[displayID] = state
                return true
            }
            if removeFromDisplay(_activeDisplayID) {
                return true
            }
            var removedAny = false
            for displayID in Array(statesByDisplay.keys) where displayID != _activeDisplayID {
                if removeFromDisplay(displayID) {
                    removedAny = true
                }
            }
            return removedAny
        }
    }

    /// Removes all unfinalized streaming `ink text1` previews across all displays, restoring any stashed
    /// formal labels displaced by those previews, and returns the removed streaming entries.
    @discardableResult
    public func cancelAllStreamingTexts() -> [InkText] {
        lock.withLock {
            var removed: [InkText] = []
            for displayID in Array(statesByDisplay.keys) {
                guard var state = statesByDisplay[displayID], !state.texts.isEmpty else { continue }
                let streaming = state.texts.filter(\.isStreaming)
                guard !streaming.isEmpty else { continue }
                removed.append(contentsOf: streaming)
                state.texts.removeAll(where: \.isStreaming)
                for entry in streaming {
                    restoreStashedFormalTextsLocked(forStreamingID: entry.id, displayID: displayID, state: &state)
                }
                statesByDisplay[displayID] = state
            }
            return removed
        }
    }

    private func handleText1(
        _ cmd: InkCommand,
        state: inout DisplayInkState,
        canvasFrames: [CGRect] = [],
        existingID: UUID? = nil,
        targetCanvasID: String? = nil,
        ownerPID: pid_t? = nil
    ) throws -> String {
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
        let bg = resolveText1Background(color: cmd.color, state: state)
        let normalizedCanvas = targetCanvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveCanvas = (normalizedCanvas?.isEmpty == false) ? normalizedCanvas : nil
        let pinnedOwnerPID: pid_t? = (effectiveCanvas == nil && (ownerPID ?? 0) > 0) ? ownerPID : nil
        let normalizedName: String? = {
            guard let trimmed = cmd.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()

        // For named persistent pills, upsert in-place by `(display, ownerPID, name)` or `(canvasID, name)`.
        let reusedPersistentID: UUID? = {
            guard existingID == nil, let name = normalizedName else { return nil }
            return state.texts.first(where: { existing in
                guard existing.name == name else { return false }
                if let cid = effectiveCanvas {
                    return existing.targetCanvasID == cid
                }
                return existing.targetCanvasID == nil && existing.ownerPID == pinnedOwnerPID
            })?.id
        }()

        let resolvedID = existingID ?? reusedPersistentID ?? UUID()
        let entry = InkText(
            id: resolvedID,
            anchor: anchor,
            text: txt,
            color: cmd.color,
            fontSize: cmd.size.map { CGFloat($0) },
            backgroundEnabled: bg.enabled,
            backgroundColor: bg.color,
            explicitBackground: bg.explicit,
            isStreaming: false,
            targetCanvasID: effectiveCanvas,
            name: normalizedName,
            ownerPID: pinnedOwnerPID,
            trackFace: cmd.trackFace
        )
        let newBounds = entry.estimatedPictureBounds(in: pictureSize)
        let newCanvasIndex = canvasFrames.lastIndex { $0.contains(entry.anchor) }
        state.texts.removeAll { existing in
            guard existing.id != resolvedID else { return false }
            let sameScope: Bool
            if existing.targetCanvasID != nil || entry.targetCanvasID != nil {
                sameScope = existing.targetCanvasID == entry.targetCanvasID
            } else {
                let existingCanvasIndex = canvasFrames.lastIndex { $0.contains(existing.anchor) }
                sameScope = existingCanvasIndex == newCanvasIndex
            }
            guard sameScope else { return false }

            // Replace any prior entry with the exact same persistent identity `(scope, ownerPID, name)`.
            if let entryName = entry.name, existing.name == entryName {
                if entry.targetCanvasID != nil || existing.ownerPID == entry.ownerPID {
                    return true
                }
            }

            // Never delete other named persistent pills due to bounding-box overlap.
            if existing.persistence == .persistent {
                return false
            }

            return existing.estimatedPictureBounds(in: pictureSize).intersects(newBounds)
        }
        if let existingIdx = state.texts.firstIndex(where: { $0.id == resolvedID }) {
            state.texts[existingIdx] = entry
        } else {
            state.texts.append(entry)
        }
        return "Rendered text1: \(txt)"
    }

    private func handlePen(
        _ cmd: InkCommand,
        state: inout DisplayInkState,
        targetCanvasID: String? = nil,
        ownerPID: pid_t? = nil
    ) throws -> String {
        let pinnedOwnerPID: pid_t? = (targetCanvasID == nil && (ownerPID ?? 0) > 0) ? ownerPID : nil
        switch cmd.gesture {
        case .stroke:
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard cmd.points[0].isAbsolute else {
                throw DesktopControlError.startWithAbsolutePoint
            }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: nil)
            let width = CGFloat(cmd.size ?? Double(penWidth(for: cmd.tool)))
            let stroke = InkStroke(
                tool: cmd.tool,
                points: cgPoints,
                color: cmd.color,
                lineWidth: width,
                targetCanvasID: targetCanvasID,
                anchorName: cmd.id,
                trackFace: cmd.trackFace,
                ownerPID: pinnedOwnerPID
            )
            state.strokes.append(stroke)
            if let last = cgPoints.last {
                state.platterCursor = InkPlatterCursor(position: last, activeTool: nil)
            }
            return "Ink \(cmd.tool.rawValue) stroke committed (\(cgPoints.count) pts)."

        case .down, .hold:
            guard state.activeTool == nil else {
                throw DesktopControlError.invalidCommandArgument("Another ink tool is already down.")
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard cmd.points[0].isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: nil)
            let first = cgPoints[0]
            let last = cgPoints.last!
            let width = CGFloat(cmd.size ?? Double(penWidth(for: cmd.tool)))
            state.activeTool = cmd.tool
            state.activeStroke = InkStroke(
                tool: cmd.tool,
                points: cgPoints,
                color: cmd.color,
                lineWidth: width,
                targetCanvasID: targetCanvasID,
                anchorName: cmd.id,
                trackFace: cmd.trackFace,
                ownerPID: pinnedOwnerPID
            )
            state.platterCursor = InkPlatterCursor(position: last, activeTool: cmd.tool)
            return "Ink \(cmd.tool.rawValue) down at (\(Int(first.x)),\(Int(first.y)))\(cgPoints.count > 1 ? " (\(cgPoints.count) pts)" : "")."

        case .move:
            guard state.activeTool == cmd.tool, var stroke = state.activeStroke else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: stroke.points.last ?? state.platterCursor.position)
            stroke.points.append(contentsOf: cgPoints)
            if let last = cgPoints.last {
                state.platterCursor = InkPlatterCursor(position: last, activeTool: cmd.tool)
            }
            state.activeStroke = stroke
            return "Ink \(cmd.tool.rawValue) moved (\(stroke.points.count) pts)."

        case .up, .lift:
            guard state.activeTool == cmd.tool, var stroke = state.activeStroke else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            if !cmd.points.isEmpty {
                let cgPoints = try resolvePoints(cmd.points, startingFrom: stroke.points.last ?? state.platterCursor.position)
                stroke.points.append(contentsOf: cgPoints)
                if let last = cgPoints.last {
                    state.platterCursor = InkPlatterCursor(position: last, activeTool: nil)
                }
            } else {
                state.platterCursor.activeTool = nil
            }
            state.strokes.append(stroke)
            state.activeStroke = nil
            state.activeTool = nil
            return "Ink \(cmd.tool.rawValue) stroke committed (\(stroke.points.count) pts)."

        default:
            throw DesktopControlError.invalidCommandArgument("Unsupported ink gesture '\(cmd.gesture.rawValue)' for \(cmd.tool.rawValue).")
        }
    }

    private func handleEraser(_ cmd: InkCommand, state: inout DisplayInkState) throws -> String {
        switch cmd.gesture {
        case .stroke:
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard cmd.points[0].isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: nil)
            var totalErased = 0
            for cg in cgPoints {
                totalErased += eraseNear(cg, in: &state.strokes)
            }
            if let last = cgPoints.last {
                state.platterCursor = InkPlatterCursor(position: last, activeTool: nil)
            }
            return "Eraser removed \(totalErased) stroke(s)."

        case .down, .hold:
            guard state.activeTool == nil else {
                throw DesktopControlError.invalidCommandArgument("Another ink tool is already down.")
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard cmd.points[0].isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: nil)
            let first = cgPoints[0]
            let last = cgPoints.last!
            var erased = 0
            for cg in cgPoints {
                erased += eraseNear(cg, in: &state.strokes)
            }
            state.activeTool = .eraser
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .eraser)
            return "Eraser down at (\(Int(first.x)),\(Int(first.y))), removed \(erased) stroke(s)."

        case .move:
            guard state.activeTool == .eraser else {
                throw DesktopControlError.invalidCommandArgument("Eraser is not down.")
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: state.platterCursor.position)
            let last = cgPoints.last!
            var erased = 0
            for cg in cgPoints {
                erased += eraseNear(cg, in: &state.strokes)
            }
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .eraser)
            return "Eraser moved to (\(Int(last.x)),\(Int(last.y))), removed \(erased) stroke(s)."

        case .up, .lift:
            guard state.activeTool == .eraser else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            var erased = 0
            if !cmd.points.isEmpty {
                let cgPoints = try resolvePoints(cmd.points, startingFrom: state.platterCursor.position)
                for cg in cgPoints {
                    erased += eraseNear(cg, in: &state.strokes)
                }
                if let last = cgPoints.last {
                    state.platterCursor = InkPlatterCursor(position: last, activeTool: nil)
                }
            } else {
                state.platterCursor.activeTool = nil
            }
            state.activeTool = nil
            return "Eraser lifted (removed \(erased) stroke(s))."

        default:
            throw DesktopControlError.invalidCommandArgument("Unsupported eraser gesture '\(cmd.gesture.rawValue)'.")
        }
    }

    private func handleSelection(
        _ cmd: InkCommand,
        state: inout DisplayInkState,
        targetCanvasID: String? = nil,
        resolvePasteCanvasID: (([CGPoint]) -> String?)? = nil
    ) throws -> String {
        if cmd.color != nil || cmd.size != nil || cmd.speed != nil {
            throw DesktopControlError.selectionRejectsAttributes
        }
        switch cmd.gesture {
        case .down, .hold:
            guard state.activeTool == nil else {
                throw DesktopControlError.liftSelectionFirst
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            guard cmd.points[0].isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: nil)
            let first = cgPoints[0]
            let last = cgPoints.last!
            state.activeTool = .selection
            state.selectionStartPoint = first
            state.selection.selectionRect = rectFrom(first, last)
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .selection)
            return "Selection started at (\(Int(first.x)),\(Int(first.y)))."

        case .move:
            guard state.activeTool == .selection, let start = state.selectionStartPoint else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            guard !cmd.points.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            let cgPoints = try resolvePoints(cmd.points, startingFrom: state.platterCursor.position)
            let last = cgPoints.last!
            state.selection.selectionRect = rectFrom(start, last)
            state.platterCursor = InkPlatterCursor(position: last, activeTool: .selection)
            return "Selection resized."

        case .up, .lift:
            guard state.activeTool == .selection, let start = state.selectionStartPoint else {
                throw DesktopControlError.inactiveInkTool(requested: cmd.tool, active: state.activeTool)
            }
            let end: CGPoint
            if !cmd.points.isEmpty {
                let cgPoints = try resolvePoints(cmd.points, startingFrom: state.platterCursor.position)
                end = cgPoints.last!
            } else {
                end = state.platterCursor.position
            }
            let rect = rectFrom(start, end)
            state.selection.selectionRect = rect
            state.selection.selectedStrokeIDs = Set(state.strokes.filter { $0.boundingRect.intersects(rect) }.map(\.id))
            state.activeTool = nil
            state.selectionStartPoint = nil
            state.platterCursor = InkPlatterCursor(position: end, activeTool: nil)
            return "Selected \(state.selection.selectedStrokeIDs.count) ink stroke(s)."

        case .copy:
            guard state.activeTool != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !state.selection.selectedStrokeIDs.isEmpty else {
                throw DesktopControlError.invalidSelectionClipboard
            }
            state.selection.clipboardStrokes = state.strokes.filter { state.selection.selectedStrokeIDs.contains($0.id) }
            return "Copied \(state.selection.clipboardStrokes.count) ink stroke(s)."

        case .cut:
            guard state.activeTool != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !state.selection.selectedStrokeIDs.isEmpty else {
                throw DesktopControlError.invalidSelectionClipboard
            }
            state.selection.clipboardStrokes = state.strokes.filter { state.selection.selectedStrokeIDs.contains($0.id) }
            state.strokes.removeAll { state.selection.selectedStrokeIDs.contains($0.id) }
            state.selection.selectedStrokeIDs.removeAll()
            return "Cut \(state.selection.clipboardStrokes.count) ink stroke(s)."

        case .paste:
            guard state.activeTool != .selection else { throw DesktopControlError.liftSelectionFirst }
            guard !state.selection.clipboardStrokes.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("Copy or cut ink on this display before pasting.")
            }
            let targetCenter = try cmd.points.first.map { try validatePoint($0) }
            var pasted: [InkStroke] = []
            let origBounds = state.selection.clipboardStrokes.reduce(CGRect.null) { $0.union($1.boundingRect) }
            let dx: CGFloat = targetCenter.map { $0.x - origBounds.midX } ?? 24.0
            let dy: CGFloat = targetCenter.map { $0.y - origBounds.midY } ?? 24.0
            for s in state.selection.clipboardStrokes {
                let shifted = s.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                let resolvedCanvasID: String? = {
                    if let resolvePasteCanvasID {
                        return resolvePasteCanvasID(shifted)
                    }
                    return targetCanvasID
                }()
                pasted.append(InkStroke(
                    tool: s.tool,
                    points: shifted,
                    color: s.color,
                    lineWidth: s.lineWidth,
                    targetCanvasID: resolvedCanvasID
                ))
            }
            state.strokes.append(contentsOf: pasted)
            return "Pasted \(pasted.count) ink stroke(s)."

        default:
            throw DesktopControlError.invalidSelectionClipboard
        }
    }

    private func eraseNear(_ point: CGPoint, radius: CGFloat = 24.0, in strokes: inout [InkStroke]) -> Int {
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

    private func resolvePoints(
        _ points: [SkydiveAppEvent.Point],
        startingFrom initialBase: CGPoint?
    ) throws -> [CGPoint] {
        var resolved: [CGPoint] = []
        resolved.reserveCapacity(points.count)
        var currentBase = initialBase
        for pt in points {
            let cg = try resolvePoint(pt, relativeTo: currentBase)
            resolved.append(cg)
            currentBase = cg
        }
        return resolved
    }

    private func resolvePoint(_ pt: SkydiveAppEvent.Point, relativeTo base: CGPoint?) throws -> CGPoint {
        if pt.isAbsolute {
            return try validatePoint(pt)
        }
        guard let base else {
            throw DesktopControlError.startWithAbsolutePoint
        }
        guard pt.x.isFinite, pt.y.isFinite else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let rx = pt.relativeX ? Double(base.x) + pt.x : pt.x
        let ry = pt.relativeY ? Double(base.y) + pt.y : pt.y
        return try validatePoint(SkydiveAppEvent.Point(x: rx, y: ry))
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

/// Pure backdrop-luminance sampler & pill contrast resolver for desktop `ink text1` replies.
/// Samples a small patch extending slightly right/down from the top-left normalized anchor
/// and resolves crisp pure white/black pill contrast when the model uses default monochrome
/// text without an explicit `ink bg on <color>` override.
public enum BackdropContrastResolver {
    public static let darkBackdropThreshold: Double = 0.35

    private static let monochromeTokens: Set<String> = [
        "white", "black", "白", "黑", "白色", "黑色"
    ]

    /// Returns `true` when `color` is `nil`, empty, or a monochrome white/black token
    /// (preserving chromatic accent colors such as `"cyan"`, `"red"`, `"yellow"`).
    public static func isMonochromeOrDefaultColor(_ color: String?) -> Bool {
        guard let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        return monochromeTokens.contains(raw.lowercased())
    }

    /// Samples a small patch around top-left `normalizedAnchor` (extending slightly right/down,
    /// clamped inside image bounds) and returns mean Rec.709 relative luminance in `[0, 1]`.
    public static func sampleRelativeLuminance(
        in cgImage: CGImage,
        normalizedAnchor: CGPoint
    ) -> Double? {
        let imgW = cgImage.width
        let imgH = cgImage.height
        guard imgW > 0, imgH > 0,
              normalizedAnchor.x.isFinite, normalizedAnchor.y.isFinite else {
            return nil
        }

        let nx = min(1.0, max(0.0, Double(normalizedAnchor.x)))
        let ny = min(1.0, max(0.0, Double(normalizedAnchor.y)))

        let patchW = min(imgW, max(4, min(120, Int((Double(imgW) * 0.08).rounded()))))
        let patchH = min(imgH, max(4, min(40, Int((Double(imgH) * 0.04).rounded()))))

        let x0 = max(0, min(imgW - 1, Int((nx * Double(imgW)).rounded(.down))))
        let y0 = max(0, min(imgH - 1, Int((ny * Double(imgH)).rounded(.down))))
        let cropW = max(1, min(patchW, imgW - x0))
        let cropH = max(1, min(patchH, imgH - y0))

        // `CGImage.cropping(to:)` uses upper-left pixel origin, matching normalized top-left anchor.
        let cropRect = CGRect(x: x0, y: y0, width: cropW, height: cropH)
        guard let cropped = cgImage.cropping(to: cropRect) else {
            return nil
        }

        let sampleW = min(cropW, 16)
        let sampleH = min(cropH, 8)
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        let pixelCount = sampleW * sampleH
        guard pixelCount > 0 else { return nil }
        var sum = 0.0
        for i in 0..<pixelCount {
            let offset = i * 4
            let r = Double(pixels[offset]) / 255.0
            let g = Double(pixels[offset + 1]) / 255.0
            let b = Double(pixels[offset + 2]) / 255.0
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return min(1.0, max(0.0, sum / Double(pixelCount)))
    }

    /// Resolves `(color, backgroundColor)` for a desktop `ink text1` entry using backdrop luminance
    /// fallback when `backgroundEnabled == true`, no explicit `ink bg on` override was active,
    /// `targetCanvasPresent == false`, the text color is monochrome/default, and a backdrop frame exists.
    public static func resolvePillContrast(
        entryColor: String?,
        entryBackgroundColor: String?,
        backgroundEnabled: Bool,
        explicitBackground: Bool,
        targetCanvasPresent: Bool,
        backdropImage: CGImage?,
        normalizedAnchor: CGPoint
    ) -> (color: String?, backgroundColor: String?) {
        guard backgroundEnabled,
              !explicitBackground,
              !targetCanvasPresent,
              isMonochromeOrDefaultColor(entryColor),
              let backdropImage,
              let luma = sampleRelativeLuminance(in: backdropImage, normalizedAnchor: normalizedAnchor) else {
            return (entryColor, entryBackgroundColor)
        }
        if luma < darkBackdropThreshold {
            return (color: "black", backgroundColor: "white")
        } else {
            return (color: "white", backgroundColor: "black")
        }
    }

    /// Normalized top-left anchor for sampling the backdrop behind the bottom-center narration capsule
    /// (`x = 0.46` centers the 8%-wide patch across `0.46...0.54`; `y = 0.82` samples `0.82...0.86`,
    /// matching the pill's real position ~68pt above the Dock on both 1512×982 and 2048×1152 displays).
    public static let narrationCapsuleNormalizedAnchor = CGPoint(x: 0.46, y: 0.82)

    /// Resolves whether the bottom narration capsule should render as a pure white `#FFFFFF` pill
    /// with black text (`true`) over dark backdrops (`luma < darkBackdropThreshold`), or as a pure
    /// black `#000000` pill with white text (`false`) over light backdrops / when no backdrop exists.
    public static func resolveNarrationUsesLightPill(
        backdropImage: CGImage?,
        normalizedAnchor: CGPoint = narrationCapsuleNormalizedAnchor
    ) -> Bool {
        guard let backdropImage,
              let luma = sampleRelativeLuminance(in: backdropImage, normalizedAnchor: normalizedAnchor) else {
            return false
        }
        return luma < darkBackdropThreshold
    }
}
