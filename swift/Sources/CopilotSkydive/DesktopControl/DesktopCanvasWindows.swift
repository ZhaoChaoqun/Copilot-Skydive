import CoreGraphics
import Foundation

/// Manager for named floating whiteboard canvases (`canvas` & `canvas.list`) aligned 1:1 with original ChatGPT Skydive (`DesktopCanvasWindows`).
public final class DesktopCanvasWindows: @unchecked Sendable {
    public struct Canvas: Equatable, Identifiable, Sendable {
        public let id: String
        public var title: String
        public var frame: CGRect
        public var isFocused: Bool
        public var displayID: CGDirectDisplayID

        public init(
            id: String,
            title: String,
            frame: CGRect,
            isFocused: Bool = false,
            displayID: CGDirectDisplayID = 0
        ) {
            self.id = id
            self.title = title
            self.frame = frame
            self.isFocused = isFocused
            self.displayID = displayID
        }
    }

    public struct CanvasWindow: Equatable, Sendable {
        public let canvas: Canvas
        public let zOrder: Int

        public init(canvas: Canvas, zOrder: Int) {
            self.canvas = canvas
            self.zOrder = zOrder
        }
    }

    private let lock = NSLock()
    private var windowsByID: [String: CanvasWindow] = [:]
    private var nextZOrder: Int = 1
    private var activeCanvasID: String?
    private var _activeDisplayID: CGDirectDisplayID = 0
    private var _pictureSize: CGSize = CGSize(width: 1512, height: 982)

    public var activeDisplayID: CGDirectDisplayID {
        get { lock.withLock { _activeDisplayID } }
        set { lock.withLock { _activeDisplayID = newValue } }
    }

    public var pictureSize: CGSize {
        get { lock.withLock { _pictureSize } }
        set { lock.withLock { _pictureSize = newValue } }
    }

    public init(pictureSize: CGSize = CGSize(width: 1512, height: 982)) {
        self._pictureSize = pictureSize
    }

    public func setActiveDisplay(_ displayID: CGDirectDisplayID) {
        lock.withLock {
            _activeDisplayID = displayID
        }
    }

    public func currentActiveDisplayID() -> CGDirectDisplayID {
        lock.withLock { _activeDisplayID }
    }

    public func listCanvases(forDisplay displayID: CGDirectDisplayID? = nil) -> [Canvas] {
        lock.withLock {
            let sorted = windowsByID.values
                .sorted { $0.zOrder < $1.zOrder }
                .map(\.canvas)
            guard let displayID, displayID != 0 else {
                return sorted
            }
            return sorted.filter { $0.displayID == displayID || $0.displayID == 0 }
        }
    }

    public func activeCanvas(forDisplay displayID: CGDirectDisplayID? = nil) -> Canvas? {
        lock.withLock {
            if let id = activeCanvasID, let active = windowsByID[id]?.canvas {
                if let displayID, displayID != 0, active.displayID != displayID, active.displayID != 0 {
                    return windowsByID.values
                        .filter { $0.canvas.displayID == displayID || $0.canvas.displayID == 0 }
                        .max(by: { $0.zOrder < $1.zOrder })?
                        .canvas
                }
                return active
            }
            if let displayID, displayID != 0 {
                return windowsByID.values
                    .filter { $0.canvas.displayID == displayID || $0.canvas.displayID == 0 }
                    .max(by: { $0.zOrder < $1.zOrder })?
                    .canvas
            }
            return nil
        }
    }

    @discardableResult
    public func removeCanvas(id rawID: String) -> Bool {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty else { return false }
        return lock.withLock {
            guard windowsByID.removeValue(forKey: id) != nil else { return false }
            if activeCanvasID == id {
                activeCanvasID = windowsByID.values.max(by: { $0.zOrder < $1.zOrder })?.canvas.id
            }
            return true
        }
    }

    @discardableResult
    public func updateCanvasFrame(
        id rawID: String,
        frame: CGRect,
        displayID: CGDirectDisplayID? = nil
    ) -> Canvas? {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0 else {
            return nil
        }
        return lock.withLock {
            guard let existing = windowsByID[id] else { return nil }
            let previous = existing.canvas
            var canvas = previous
            canvas.frame = frame
            if let displayID, displayID != 0 {
                canvas.displayID = displayID
            }
            windowsByID[id] = CanvasWindow(canvas: canvas, zOrder: existing.zOrder)
            return previous
        }
    }

    private static func safeRoundedInt(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = min(max(value.rounded(), CGFloat(-1_000_000)), CGFloat(1_000_000))
        return Int(clamped)
    }

    public static func formattedSummary(for canvas: Canvas) -> String {
        let x1 = safeRoundedInt(canvas.frame.minX)
        let y1 = safeRoundedInt(canvas.frame.minY)
        let x2 = safeRoundedInt(canvas.frame.maxX)
        let y2 = safeRoundedInt(canvas.frame.maxY)
        let w = safeRoundedInt(canvas.frame.width)
        let h = safeRoundedInt(canvas.frame.height)
        let focusTag = canvas.isFocused ? " [focused]" : ""
        return "\(canvas.id)\(focusTag) \"\(canvas.title)\" (\(x1),\(y1),\(x2),\(y2); \(w)x\(h))"
    }

    /// Clamps a canvas rectangle into `bounds` while preserving its exact `(width, height)`
    /// whenever the size fits inside `bounds`.
    public static func clampCanvasFrame(_ frame: CGRect, toBounds bounds: CGRect) -> CGRect {
        guard bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite else {
            return frame
        }
        let clampedW = min(max(1.0, frame.width), bounds.width)
        let clampedH = min(max(1.0, frame.height), bounds.height)
        let maxX = bounds.maxX - clampedW
        let maxY = bounds.maxY - clampedH
        let clampedX = min(max(frame.minX, bounds.minX), maxX)
        let clampedY = min(max(frame.minY, bounds.minY), maxY)
        return CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    private func validateCanvasCoordinates(x1: Double, y1: Double, x2: Double, y2: Double, pictureSize: CGSize) throws -> CGRect {
        guard x1.isFinite, y1.isFinite, x2.isFinite, y2.isFinite else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let maxW = max(1.0, Double(pictureSize.width))
        let maxH = max(1.0, Double(pictureSize.height))
        guard x1 >= 0, y1 >= 0, x2 >= 0, y2 >= 0,
              x1 <= maxW, y1 <= maxH, x2 <= maxW, y2 <= maxH else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        return CGRect(
            x: min(x1, x2),
            y: min(y1, y2),
            width: max(120, abs(x2 - x1)),
            height: max(100, abs(y2 - y1))
        )
    }

    private func validateCanvasOrigin(
        x: Double,
        y: Double,
        preservingSize size: CGSize,
        pictureSize: CGSize
    ) throws -> CGRect {
        guard x.isFinite, y.isFinite else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let maxW = max(1.0, Double(pictureSize.width))
        let maxH = max(1.0, Double(pictureSize.height))
        guard x >= 0, y >= 0, x <= maxW, y <= maxH else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let preservedW = min(max(1.0, Double(size.width)), maxW)
        let preservedH = min(max(1.0, Double(size.height)), maxH)
        let raw = CGRect(x: x, y: y, width: preservedW, height: preservedH)
        return Self.clampCanvasFrame(raw, toBounds: CGRect(x: 0, y: 0, width: maxW, height: maxH))
    }

    private func validateCanvasResizeDimensions(
        width: Double,
        height: Double,
        preservingOrigin origin: CGPoint,
        pictureSize: CGSize
    ) throws -> CGRect {
        guard width.isFinite, height.isFinite else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let maxW = max(1.0, Double(pictureSize.width))
        let maxH = max(1.0, Double(pictureSize.height))
        guard width > 0, height > 0, width <= maxW, height <= maxH else {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        let resolvedW = min(max(120.0, width), maxW)
        let resolvedH = min(max(100.0, height), maxH)
        let raw = CGRect(x: Double(origin.x), y: Double(origin.y), width: resolvedW, height: resolvedH)
        return Self.clampCanvasFrame(raw, toBounds: CGRect(x: 0, y: 0, width: maxW, height: maxH))
    }

    private static let allowedCanvasIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")

    /// Executes `canvas` or `canvas.list` commands (`create`, `open`, `focus`, `close`, `move`, `resize`, `list`).
    public func handle(command: SkydiveAppEvent.Command, activeDisplayID overrideDisplayID: CGDirectDisplayID? = nil) throws -> String {
        if command.kind == .canvasList {
            let list = listCanvases()
            if list.isEmpty {
                return "No active canvases."
            }
            let lines = list.map { "- \(Self.formattedSummary(for: $0))" }
            return (["Active canvases (\(list.count)):"] + lines).joined(separator: "\n")
        }

        let operation = command.canvasOperation ?? .open
        let rawID = (command.placement?.canvasID ?? command.placement?.id)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch operation {
        case .close:
            guard let id = rawID, !id.isEmpty else {
                throw DesktopControlError.targetWindowNotVisible
            }
            guard removeCanvas(id: id) else { throw DesktopControlError.targetWindowNotVisible }
            return "Closed canvas '\(id)'."

        case .focus:
            guard let id = rawID, !id.isEmpty else {
                throw DesktopControlError.targetWindowNotVisible
            }
            let focused: Canvas? = lock.withLock {
                guard let existing = windowsByID[id] else { return nil }
                bringToFrontLocked(id: id, canvas: existing.canvas)
                return windowsByID[id]?.canvas
            }
            guard let focused else { throw DesktopControlError.targetWindowNotVisible }
            return "Focused canvas \(Self.formattedSummary(for: focused))."

        case .clear:
            if let id = rawID, !id.isEmpty {
                let existing = lock.withLock { windowsByID[id]?.canvas }
                guard let existing else { throw DesktopControlError.targetWindowNotVisible }
                return "Cleared canvas \(Self.formattedSummary(for: existing))."
            }
            closeAll()
            return "Cleared all canvases."

        case .rename:
            guard let id = rawID, !id.isEmpty else {
                throw DesktopControlError.targetWindowNotVisible
            }
            let newTitle = (command.placement?.title ?? command.text)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? id
            let updated: Canvas? = lock.withLock {
                guard let existing = windowsByID[id] else { return nil }
                var canvas = existing.canvas
                canvas.title = newTitle
                windowsByID[id] = CanvasWindow(canvas: canvas, zOrder: existing.zOrder)
                return canvas
            }
            guard let updated else { throw DesktopControlError.targetWindowNotVisible }
            return "Renamed canvas \(Self.formattedSummary(for: updated))."

        case .move:
            let moved = try updateExistingCanvas(
                rawID: rawID,
                overrideDisplayID: overrideDisplayID,
                rawTitle: command.placement?.title ?? command.text
            ) { existing, currentPictureSize in
                if let pl = command.placement {
                    let hasAnyCoord = pl.x1 != nil || pl.y1 != nil || pl.x2 != nil || pl.y2 != nil
                    if hasAnyCoord {
                        if let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                            return try validateCanvasCoordinates(x1: x1, y1: y1, x2: x2, y2: y2, pictureSize: currentPictureSize)
                        }
                        if let x1 = pl.x1, let y1 = pl.y1, pl.x2 == nil, pl.y2 == nil {
                            return try validateCanvasOrigin(
                                x: x1,
                                y: y1,
                                preservingSize: existing.frame.size,
                                pictureSize: currentPictureSize
                            )
                        }
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                }
                if let p1 = command.point, let p2 = command.secondaryPoint {
                    return try validateCanvasCoordinates(x1: p1.x, y1: p1.y, x2: p2.x, y2: p2.y, pictureSize: currentPictureSize)
                }
                if let p1 = command.point {
                    return try validateCanvasOrigin(
                        x: p1.x,
                        y: p1.y,
                        preservingSize: existing.frame.size,
                        pictureSize: currentPictureSize
                    )
                }
                throw DesktopControlError.invalidCommandArgument("Use canvas move id <ID> X,Y or X1,Y1,X2,Y2.")
            }
            return "Moved canvas \(Self.formattedSummary(for: moved))."

        case .resize:
            let resized = try updateExistingCanvas(
                rawID: rawID,
                overrideDisplayID: overrideDisplayID,
                rawTitle: command.placement?.title ?? command.text
            ) { existing, currentPictureSize in
                if let pl = command.placement {
                    let hasAnyCoord = pl.x1 != nil || pl.y1 != nil || pl.x2 != nil || pl.y2 != nil
                    if hasAnyCoord {
                        if let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                            return try validateCanvasCoordinates(x1: x1, y1: y1, x2: x2, y2: y2, pictureSize: currentPictureSize)
                        }
                        if let w = pl.x1, let h = pl.y1, pl.x2 == nil, pl.y2 == nil {
                            return try validateCanvasResizeDimensions(
                                width: w,
                                height: h,
                                preservingOrigin: existing.frame.origin,
                                pictureSize: currentPictureSize
                            )
                        }
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                }
                if let p1 = command.point, let p2 = command.secondaryPoint {
                    return try validateCanvasCoordinates(x1: p1.x, y1: p1.y, x2: p2.x, y2: p2.y, pictureSize: currentPictureSize)
                }
                throw DesktopControlError.invalidCommandArgument("Use canvas resize id <ID> W,H or X1,Y1,X2,Y2.")
            }
            return "Resized canvas \(Self.formattedSummary(for: resized))."

        case .open:
            if let rawID {
                guard !rawID.isEmpty,
                      rawID.unicodeScalars.allSatisfy({ Self.allowedCanvasIDCharacters.contains($0) }) else {
                    throw DesktopControlError.invalidCommandArgument("Canvas ID must match [a-z0-9_-].")
                }
            }
            let rawTitle = (command.placement?.title ?? command.text)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let opened: Canvas = try lock.withLock {
                let currentPictureSize = _pictureSize
                let id = (rawID?.isEmpty == false) ? rawID! : "canvas_\(nextZOrder)"
                let existing = windowsByID[id]?.canvas
                let existingSize = existing?.frame.size ?? CGSize(width: 720, height: 520)
                let rect: CGRect = try {
                    if let pl = command.placement {
                        let hasAnyCoord = pl.x1 != nil || pl.y1 != nil || pl.x2 != nil || pl.y2 != nil
                        if hasAnyCoord {
                            if let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                                return try validateCanvasCoordinates(x1: x1, y1: y1, x2: x2, y2: y2, pictureSize: currentPictureSize)
                            }
                            if let x1 = pl.x1, let y1 = pl.y1, pl.x2 == nil, pl.y2 == nil {
                                return try validateCanvasOrigin(
                                    x: x1,
                                    y: y1,
                                    preservingSize: existingSize,
                                    pictureSize: currentPictureSize
                                )
                            }
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                    }
                    if let p1 = command.point, let p2 = command.secondaryPoint {
                        return try validateCanvasCoordinates(x1: p1.x, y1: p1.y, x2: p2.x, y2: p2.y, pictureSize: currentPictureSize)
                    }
                    if let p1 = command.point {
                        return try validateCanvasOrigin(
                            x: p1.x,
                            y: p1.y,
                            preservingSize: existingSize,
                            pictureSize: currentPictureSize
                        )
                    }
                    return CGRect(x: 160, y: 120, width: 720, height: 520)
                }()
                let title = (rawTitle?.isEmpty == false) ? rawTitle! : (existing?.title ?? id)
                let resolvedDisplayID = resolveDisplayIDLocked(override: overrideDisplayID, fallback: existing?.displayID ?? 0)
                let canvas = Canvas(
                    id: id,
                    title: title,
                    frame: rect,
                    isFocused: true,
                    displayID: resolvedDisplayID
                )
                bringToFrontLocked(id: id, canvas: canvas)
                return windowsByID[id]?.canvas ?? canvas
            }
            return "Opened canvas \(Self.formattedSummary(for: opened))."
        }
    }

    private func updateExistingCanvas(
        rawID: String?,
        overrideDisplayID: CGDirectDisplayID?,
        rawTitle: String?,
        resolveRect: (Canvas, CGSize) throws -> CGRect
    ) throws -> Canvas {
        if let rawID {
            guard !rawID.isEmpty,
                  rawID.unicodeScalars.allSatisfy({ Self.allowedCanvasIDCharacters.contains($0) }) else {
                throw DesktopControlError.invalidCommandArgument("Canvas ID must match [a-z0-9_-].")
            }
        }
        let trimmedTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try lock.withLock {
            let targetID = rawID ?? activeCanvasID
            guard let id = targetID, !id.isEmpty,
                  let existing = windowsByID[id]?.canvas else {
                throw DesktopControlError.targetWindowNotVisible
            }
            let rect = try resolveRect(existing, _pictureSize)
            let title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : existing.title
            let resolvedDisplayID = resolveDisplayIDLocked(override: overrideDisplayID, fallback: existing.displayID)
            let canvas = Canvas(
                id: id,
                title: title,
                frame: rect,
                isFocused: true,
                displayID: resolvedDisplayID
            )
            bringToFrontLocked(id: id, canvas: canvas)
            return windowsByID[id]?.canvas ?? canvas
        }
    }

    private func resolveDisplayIDLocked(
        override overrideDisplayID: CGDirectDisplayID?,
        fallback: CGDirectDisplayID
    ) -> CGDirectDisplayID {
        if let overrideDisplayID, overrideDisplayID != 0 {
            return overrideDisplayID
        }
        if _activeDisplayID != 0 {
            return _activeDisplayID
        }
        return fallback
    }

    public func closeAll() {
        lock.withLock {
            windowsByID.removeAll()
            activeCanvasID = nil
        }
    }

    private func bringToFrontLocked(id: String, canvas: Canvas) {
        for (existingID, win) in windowsByID {
            var copy = win.canvas
            copy.isFocused = false
            windowsByID[existingID] = CanvasWindow(canvas: copy, zOrder: win.zOrder)
        }
        var focusedCanvas = canvas
        focusedCanvas.isFocused = true
        windowsByID[id] = CanvasWindow(canvas: focusedCanvas, zOrder: nextZOrder)
        nextZOrder += 1
        activeCanvasID = id
    }
}
