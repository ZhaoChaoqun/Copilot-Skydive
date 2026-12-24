import CoreGraphics
import Foundation

/// Manager for named floating whiteboard canvases (`canvas` & `canvas.list`) aligned 1:1 with original ChatGPT Skydive (`DesktopCanvasWindows`).
public final class DesktopCanvasWindows: @unchecked Sendable {
    public struct Canvas: Equatable, Identifiable, Sendable {
        public let id: String
        public var title: String
        public var frame: CGRect
        public var isFocused: Bool

        public init(id: String, title: String, frame: CGRect, isFocused: Bool = false) {
            self.id = id
            self.title = title
            self.frame = frame
            self.isFocused = isFocused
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

    public init() {}

    public func listCanvases() -> [Canvas] {
        lock.withLock {
            windowsByID.values
                .sorted { $0.zOrder < $1.zOrder }
                .map(\.canvas)
        }
    }

    public func activeCanvas() -> Canvas? {
        lock.withLock {
            guard let id = activeCanvasID else { return nil }
            return windowsByID[id]?.canvas
        }
    }

    public static func formattedSummary(for canvas: Canvas) -> String {
        let x1 = Int(canvas.frame.minX.rounded())
        let y1 = Int(canvas.frame.minY.rounded())
        let x2 = Int(canvas.frame.maxX.rounded())
        let y2 = Int(canvas.frame.maxY.rounded())
        let w = Int(canvas.frame.width.rounded())
        let h = Int(canvas.frame.height.rounded())
        let focusTag = canvas.isFocused ? " [focused]" : ""
        return "\(canvas.id)\(focusTag) \"\(canvas.title)\" (\(x1),\(y1),\(x2),\(y2); \(w)x\(h))"
    }

    /// Executes `canvas` or `canvas.list` commands (`create`, `open`, `focus`, `close`, `move`, `resize`, `list`).
    public func handle(command: SkydiveAppEvent.Command) throws -> String {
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
            let removed = lock.withLock { () -> Bool in
                guard windowsByID.removeValue(forKey: id) != nil else { return false }
                if activeCanvasID == id {
                    activeCanvasID = windowsByID.values.max(by: { $0.zOrder < $1.zOrder })?.canvas.id
                }
                return true
            }
            guard removed else { throw DesktopControlError.targetWindowNotVisible }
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

        case .move, .resize, .open:
            // open / create / update / move / resize
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")
            if let rawID, !rawID.isEmpty {
                guard rawID.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                    throw DesktopControlError.invalidCommandArgument("Canvas ID must match [a-z0-9_-].")
                }
            }
            let rect: CGRect = {
                if let pl = command.placement,
                   let x1 = pl.x1, let y1 = pl.y1, let x2 = pl.x2, let y2 = pl.y2 {
                    return CGRect(
                        x: min(x1, x2),
                        y: min(y1, y2),
                        width: max(120, abs(x2 - x1)),
                        height: max(100, abs(y2 - y1))
                    )
                }
                if let p1 = command.point, let p2 = command.secondaryPoint {
                    return CGRect(
                        x: min(p1.x, p2.x),
                        y: min(p1.y, p2.y),
                        width: max(120, abs(p2.x - p1.x)),
                        height: max(100, abs(p2.y - p1.y))
                    )
                }
                return CGRect(x: 160, y: 120, width: 720, height: 520)
            }()
            let rawTitle = (command.placement?.title ?? command.text)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let opened: Canvas = lock.withLock {
                let id = (rawID?.isEmpty == false) ? rawID! : "canvas_\(nextZOrder)"
                let existingTitle = windowsByID[id]?.canvas.title
                let title = (rawTitle?.isEmpty == false) ? rawTitle! : (existingTitle ?? id)
                let canvas = Canvas(id: id, title: title, frame: rect, isFocused: true)
                bringToFrontLocked(id: id, canvas: canvas)
                return windowsByID[id]?.canvas ?? canvas
            }
            return "Opened canvas \(Self.formattedSummary(for: opened))."
        }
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
