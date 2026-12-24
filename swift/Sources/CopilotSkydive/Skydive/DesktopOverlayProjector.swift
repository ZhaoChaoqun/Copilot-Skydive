import AppKit
import CoreGraphics
import Foundation

// MARK: - Canonical Overlay / Canvas / Ink -> AppState Unidirectional Projector

extension DesktopSession {

    // MARK: - AppState Dismissal & Drag Callbacks

    internal func wireOverlayAppStateCallbacks() {
        state.onFloatingLabelDismissed = { [weak self] labelID in
            guard let self else { return }
            if labelID.lowercased().hasPrefix("ink_text_") {
                _ = self.inkLayer.removeText(matchingSyncID: labelID)
                if let active = self.replyState.activeStreamingInkText,
                   "ink_text_\(active.id.uuidString.prefix(8).lowercased())" == labelID.lowercased() {
                    self.replyState.activeStreamingInkText = nil
                    self.replyState.dismissedStreamingText1 = true
                }
            } else {
                _ = self.drawingOverlay.removeDrawing(id: labelID)
            }
        }

        state.onShapeGroupDismissed = { [weak self] shapeIDs in
            self?.handleShapeGroupDismissed(shapeIDs)
        }

        state.onGlassPlatterDismissed = { [weak self] platterID, removedLabelIDs in
            guard let self else { return }
            _ = self.drawingOverlay.removeDrawing(id: platterID)
            for labelID in removedLabelIDs {
                if labelID.lowercased().hasPrefix("ink_text_") {
                    _ = self.inkLayer.removeText(matchingSyncID: labelID)
                } else {
                    _ = self.drawingOverlay.removeDrawing(id: labelID)
                }
            }
        }

        state.onGlassPlatterMoved = { [weak self] platterID, newScreenRect, movedLabels in
            guard let self else { return }
            let space = self.commandExecutor.coordinateSpace
            let scaleX = CGFloat(max(1e-6, space.scaleX))
            let scaleY = CGFloat(max(1e-6, space.scaleY))
            let picOrigin = CoordinateResolver.cgPointToFramePixel(newScreenRect.origin, in: space)
            let picRect = CGRect(
                x: picOrigin.x,
                y: picOrigin.y,
                width: newScreenRect.width / scaleX,
                height: newScreenRect.height / scaleY
            )
            _ = self.drawingOverlay.updatePlatterRect(id: platterID, rect: picRect)

            let picW = CGFloat(max(1.0, space.frameWidth))
            let picH = CGFloat(max(1.0, space.frameHeight))
            for moved in movedLabels {
                let picPoint = CGPoint(
                    x: CGFloat(moved.x) * picW,
                    y: CGFloat(moved.y) * picH
                )
                if moved.id.lowercased().hasPrefix("ink_text_") {
                    _ = self.inkLayer.updateTextAnchor(matchingSyncID: moved.id, anchor: picPoint)
                } else {
                    _ = self.drawingOverlay.updateLabelOrigin(id: moved.id, origin: picPoint)
                }
            }
        }
    }

    // MARK: - Canonical Model Command Handlers (CommandExecutor Delegates)

    internal nonisolated func handleLeftClickDismissAnnotation(at point: CGPoint) -> Bool {
        let picPoint = CoordinateResolver.cgPointToFramePixel(point, in: commandExecutor.coordinateSpace)
        let activeCanvasIDs = Set(canvasWindows.listCanvases().map { $0.id.lowercased() })
        if let dismissedInkText = inkLayer.dismissTextAt(
            point: picPoint,
            excluding: { entry in
                guard let cid = entry.targetCanvasID?.lowercased() else { return false }
                return activeCanvasIDs.contains(cid)
            }
        ) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resolvedInkTextContrastByID.removeValue(forKey: dismissedInkText.id)
                self.inkTextAttachedPIDByID.removeValue(forKey: dismissedInkText.id)
                if self.replyState.activeStreamingInkText?.id == dismissedInkText.id {
                    self.replyState.activeStreamingInkText = nil
                    self.replyState.dismissedStreamingText1 = true
                }
                self.syncInkLayerToAppState()
            }
            return true
        }
        let dismissed = drawingOverlay.dismissAnnotationAt(point: picPoint, target: .desktop)
        if dismissed {
            Task { @MainActor [weak self] in
                self?.syncDrawingOverlayToAppState()
            }
        }
        return dismissed
    }

    internal nonisolated func handleDrawingCommand(_ command: SkydiveAppEvent.Command) throws -> String {
        let target: DesktopDrawingOverlay.Target = {
            if let cid = command.placement?.canvasID, !cid.isEmpty {
                return .canvas(cid.lowercased())
            }
            return .desktop
        }()
        let summary = try drawingOverlay.apply(command: command, target: target)
        let clearedDesktopInk = (command.kind == .annotationsClear && target == .desktop)
        if clearedDesktopInk {
            inkLayer.reset()
            Task { @MainActor [weak self] in
                self?.state.requestNarrationInterrupt(.clearCommand)
            }
        }
        Task { @MainActor [weak self] in
            if clearedDesktopInk {
                self?.resolvedInkTextContrastByID.removeAll()
                self?.inkTextAttachedPIDByID.removeAll()
                self?.replyState.activeStreamingInkText = nil
                self?.replyState.dismissedStreamingText1 = false
            }
            self?.syncDrawingOverlayToAppState()
        }
        return summary
    }

    private nonisolated static func canvasContaining(
        rect: CGRect,
        activeCanvases: [DesktopCanvasWindows.Canvas],
        focusedCanvas: DesktopCanvasWindows.Canvas?
    ) -> DesktopCanvasWindows.Canvas? {
        if let focused = focusedCanvas, focused.frame.intersects(rect) {
            return focused
        }
        return activeCanvases.last { $0.frame.intersects(rect) }
    }

    private nonisolated static func canvasContaining(
        point: CGPoint,
        activeCanvases: [DesktopCanvasWindows.Canvas],
        focusedCanvas: DesktopCanvasWindows.Canvas?
    ) -> DesktopCanvasWindows.Canvas? {
        if let focused = focusedCanvas, focused.frame.contains(point) {
            return focused
        }
        return activeCanvases.last { $0.frame.contains(point) }
    }

    private nonisolated func resolveInkTargetCanvasID(
        for ink: SkydiveAppEvent.Ink,
        activeCanvases: [DesktopCanvasWindows.Canvas],
        focusedCanvas: DesktopCanvasWindows.Canvas?
    ) -> String? {
        guard !activeCanvases.isEmpty else { return nil }
        switch ink.tool {
        case .text1:
            let anchor: CGPoint
            if let pt = ink.points.first, pt.isAbsolute {
                anchor = CGPoint(x: pt.x, y: pt.y)
            } else {
                anchor = CGPoint(x: inkLayer.pictureSize.width * 0.5, y: inkLayer.pictureSize.height * 0.85)
            }
            return Self.canvasContaining(
                point: anchor,
                activeCanvases: activeCanvases,
                focusedCanvas: focusedCanvas
            )?.id.lowercased()

        case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7, .bg:
            guard ink.gesture == .stroke || ink.gesture == .down || ink.gesture == .hold else {
                return nil
            }
            let absPoints = ink.points.filter(\.isAbsolute).map { CGPoint(x: $0.x, y: $0.y) }
            guard let first = absPoints.first else {
                if ink.tool == .bg, ink.gesture == .down {
                    return Self.canvasContaining(
                        point: inkLayer.cursor.position,
                        activeCanvases: activeCanvases,
                        focusedCanvas: focusedCanvas
                    )?.id.lowercased()
                }
                return nil
            }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in absPoints.dropFirst() {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            let rect = CGRect(
                x: minX,
                y: minY,
                width: max(4, maxX - minX),
                height: max(4, maxY - minY)
            )
            return Self.canvasContaining(
                rect: rect,
                activeCanvases: activeCanvases,
                focusedCanvas: focusedCanvas
            )?.id.lowercased()

        case .selection:
            guard ink.gesture == .paste, let pt = ink.points.first, pt.isAbsolute else {
                return nil
            }
            return Self.canvasContaining(
                point: CGPoint(x: pt.x, y: pt.y),
                activeCanvases: activeCanvases,
                focusedCanvas: focusedCanvas
            )?.id.lowercased()

        case .eraser:
            return nil
        }
    }

    internal nonisolated func handleCanvasCommand(_ command: SkydiveAppEvent.Command) throws -> String {
        let activeCanvasesBefore = canvasWindows.listCanvases()
        let summary = try canvasWindows.handle(command: command)

        var removedTextIDs: [UUID] = []
        if command.kind == .canvas {
            let operation = command.canvasOperation ?? .open
            let rawID = (command.placement?.canvasID ?? command.placement?.id)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            let clearedCanvasIDs: Set<String>
            switch operation {
            case .clear:
                if let id = rawID, !id.isEmpty {
                    drawingOverlay.clearAll(target: .canvas(id))
                    clearedCanvasIDs = [id]
                } else {
                    drawingOverlay.clearAllCanvases()
                    clearedCanvasIDs = Set(activeCanvasesBefore.map { $0.id.lowercased() })
                }
            case .close:
                if let id = rawID, !id.isEmpty {
                    drawingOverlay.clearAll(target: .canvas(id))
                    clearedCanvasIDs = [id]
                } else {
                    clearedCanvasIDs = []
                }
            default:
                clearedCanvasIDs = []
            }

            if !clearedCanvasIDs.isEmpty {
                _ = inkLayer.removeStrokes(allDisplays: true) { stroke in
                    guard let cid = stroke.targetCanvasID?.lowercased() else { return false }
                    return clearedCanvasIDs.contains(cid)
                }
                let removedTexts = inkLayer.clearTexts(allDisplays: true) { entry in
                    guard let cid = entry.targetCanvasID?.lowercased() else { return true }
                    return !clearedCanvasIDs.contains(cid)
                }
                removedTextIDs = removedTexts.map(\.id)
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            for textID in removedTextIDs {
                self.resolvedInkTextContrastByID.removeValue(forKey: textID)
                self.inkTextAttachedPIDByID.removeValue(forKey: textID)
                if self.replyState.activeStreamingInkText?.id == textID {
                    self.replyState.activeStreamingInkText = nil
                }
            }
            self.syncCanvasWindowsToAppState()
            self.syncDrawingOverlayToAppState()
        }
        return summary
    }

    internal nonisolated func handleInkCommand(_ ink: SkydiveAppEvent.Ink) throws -> String {
        let activeCanvases = canvasWindows.listCanvases()
        let focusedCanvas = canvasWindows.activeCanvas() ?? activeCanvases.last
        let canvasFrames = activeCanvases.map(\.frame)
        let targetCanvasID = resolveInkTargetCanvasID(
            for: ink,
            activeCanvases: activeCanvases,
            focusedCanvas: focusedCanvas
        )
        let streamingID = consumeFinalizingStreamingInkTextID()
        let summary: String
        do {
            if ink.tool == .text1, let streamingID {
                summary = try inkLayer.finalizeStreamingText1(
                    id: streamingID,
                    command: ink,
                    canvasFrames: canvasFrames,
                    targetCanvasID: targetCanvasID
                )
            } else {
                summary = try inkLayer.execute(
                    ink,
                    canvasFrames: canvasFrames,
                    targetCanvasID: targetCanvasID
                )
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.syncInkLayerToAppState()
            }
            throw error
        }
        Task { @MainActor [weak self] in
            self?.syncInkLayerToAppState()
        }
        return summary
    }

    @discardableResult
    internal func projectStreamingInkText1(
        id: UUID,
        preview: DesktopCommandSyntax.PartialInkText1Preview
    ) -> Bool {
        let activeCanvases = canvasWindows.listCanvases()
        let focusedCanvas = canvasWindows.activeCanvas() ?? activeCanvases.last
        let canvasFrames = activeCanvases.map(\.frame)
        let targetCanvasID: String? = preview.point.isAbsolute
            ? Self.canvasContaining(
                point: CGPoint(x: preview.point.x, y: preview.point.y),
                activeCanvases: activeCanvases,
                focusedCanvas: focusedCanvas
            )?.id.lowercased()
            : nil
        do {
            _ = try inkLayer.beginOrUpdateStreamingText1(
                id: id,
                point: preview.point,
                text: preview.text,
                color: preview.color,
                size: preview.size,
                canvasFrames: canvasFrames,
                targetCanvasID: targetCanvasID
            )
            syncInkLayerToAppState()
            return true
        } catch {
            return false
        }
    }

    internal func cancelStreamingInkText1(id: UUID) {
        let removed = inkLayer.cancelStreamingText1(id: id)
        resolvedInkTextContrastByID.removeValue(forKey: id)
        inkTextAttachedPIDByID.removeValue(forKey: id)
        if removed {
            syncInkLayerToAppState()
        }
    }

    internal func cancelAllStreamingInkTexts() {
        let removed = inkLayer.cancelAllStreamingTexts()
        guard !removed.isEmpty else { return }
        for entry in removed {
            resolvedInkTextContrastByID.removeValue(forKey: entry.id)
            inkTextAttachedPIDByID.removeValue(forKey: entry.id)
        }
        syncInkLayerToAppState()
    }

    // MARK: - Canonical Overlay / Canvas / Ink -> AppState HUD Projection

    internal func handleShapeGroupDismissed(_ shapeIDs: Set<String>) {
        guard !shapeIDs.isEmpty else { return }
        var removedFromCanonical = false
        for rawID in shapeIDs {
            let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { continue }
            if normalized.hasPrefix("ink_") && !normalized.hasPrefix("ink_text_") {
                if inkLayer.removeStroke(matchingSyncID: normalized) {
                    removedFromCanonical = true
                    continue
                }
            }
            if drawingOverlay.removeDrawing(id: normalized) {
                removedFromCanonical = true
            } else if inkLayer.removeStroke(matchingSyncID: normalized) {
                removedFromCanonical = true
            }
        }
        if removedFromCanonical {
            syncDrawingOverlayToAppState()
        }
    }

    internal func publishProseNarrationWithBackdropContrast(_ text: String, isStreaming: Bool) {
        let usesLightPill = BackdropContrastResolver.resolveNarrationUsesLightPill(
            backdropImage: latestBackdropImage
        )
        state.publishProseNarration(text, isStreaming: isStreaming, usesLightPill: usesLightPill)
        state.blossomStatus.setProseTaskTitle(text)
    }

    /// Builds a compact description of currently visible annotations & canvases.
    public func buildVisibleOverlayContext() -> String {
        let drawings = drawingOverlay.allDrawings(for: .desktop)
        let canvases = canvasWindows.listCanvases()
        if drawings.isEmpty && canvases.isEmpty {
            return "No active desktop annotations or canvases."
        }
        var lines: [String] = []
        if !drawings.isEmpty {
            lines.append("Desktop annotations (\(drawings.count)): " + drawings.map { "\($0.id):\($0.kind.rawValue)" }.joined(separator: ", "))
        }
        if !canvases.isEmpty {
            lines.append(
                "Active canvases (\(canvases.count)): "
                    + canvases.map(DesktopCanvasWindows.formattedSummary(for:)).joined(separator: "; ")
            )
        }
        return lines.joined(separator: "\n")
    }

    internal func syncDrawingOverlayToAppStateForTesting() {
        syncDrawingOverlayToAppState()
    }

    internal func syncDrawingOverlayToAppState() {
        let space = commandExecutor.coordinateSpace
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let allByTarget = drawingOverlay.allTargetsAndDrawings()
        let canvasesByID = Dictionary(
            uniqueKeysWithValues: canvasWindows.listCanvases().map { ($0.id.lowercased(), $0) }
        )

        state.clearShapesOnly()
        state.clearFloatingLabels()
        state.clearGlassPlatters()

        let activeDisplayID = drawingOverlay.activeDisplayID

        for (target, drawings) in allByTarget {
            let canvasID: String?
            let targetDisplayID: CGDirectDisplayID?
            switch target {
            case .desktop:
                canvasID = nil
                targetDisplayID = activeDisplayID
            case .display(let id):
                // Only project drawings belonging to the currently active display onto the live HUD;
                // drawings on other displays remain preserved inside `drawingOverlay` until switched back.
                guard id == activeDisplayID else { continue }
                canvasID = nil
                targetDisplayID = id
            case .canvas(let id):
                canvasID = id
                targetDisplayID = nil
            }

            for d in drawings {
                switch d.kind {
                case .box, .rect, .fill:
                    if let r = d.rect {
                        let screenRect = CGRect(
                            origin: picturePointToScreen(r.origin, in: space),
                            size: CGSize(
                                width: r.width * scaleX,
                                height: r.height * scaleY
                            )
                        )
                        let effectiveFillOpacity: CGFloat = d.kind == .fill
                            ? 0.85
                            : (d.fillColor != nil ? 0.45 : 0.0)
                        state.addShape(DrawnShape(
                            kind: .rect,
                            color: DrawnShapeColor.parse(d.strokeColor ?? d.fillColor),
                            fillColor: d.fillColor.map { DrawnShapeColor.parse($0) },
                            hasStroke: d.kind != .fill || d.strokeColor != nil,
                            lineWidth: d.lineWidth,
                            fillOpacity: effectiveFillOpacity,
                            rect: screenRect,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .line:
                    let start = d.startPoint ?? d.points.first
                    let end = d.endPoint ?? (d.points.count >= 2 ? d.points[1] : nil)
                    if let start, let end {
                        state.addShape(DrawnShape(
                            kind: .line,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            startPoint: picturePointToScreen(start, in: space),
                            endPoint: picturePointToScreen(end, in: space),
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .circle:
                    if let c = d.center, let r = d.radius {
                        let hasFill = d.fillColor != nil
                        state.addShape(DrawnShape(
                            kind: .circle,
                            color: DrawnShapeColor.parse(d.strokeColor ?? d.fillColor),
                            fillColor: d.fillColor.map { DrawnShapeColor.parse($0) },
                            hasStroke: d.strokeColor != nil || !hasFill,
                            lineWidth: d.lineWidth,
                            fillOpacity: hasFill ? 0.55 : 0.0,
                            center: picturePointToScreen(c, in: space),
                            radius: r * scaleX,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .arc:
                    if let c = d.center, let r = d.radius {
                        state.addShape(DrawnShape(
                            kind: .arc,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            center: picturePointToScreen(c, in: space),
                            radius: r * scaleX,
                            startAngle: d.startAngle,
                            endAngle: d.endAngle,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .polyline:
                    if d.points.count >= 2 {
                        state.addShape(DrawnShape(
                            kind: .polyline,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            points: d.points.map { picturePointToScreen($0, in: space) },
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .platter:
                    if let r = d.rect {
                        let screenRect = CGRect(
                            origin: picturePointToScreen(r.origin, in: space),
                            size: CGSize(
                                width: r.width * scaleX,
                                height: r.height * scaleY
                            )
                        )
                        let tintSource = d.tintColor ?? d.fillColor
                        state.upsertGlassPlatter(
                            id: d.id,
                            screenRect: screenRect,
                            tint: tintSource.map { DrawnShapeColor.parse($0) },
                            cornerRadius: d.cornerRadius,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        )
                    }

                case .label:
                    if let p = d.rect?.origin ?? d.points.first, let txt = d.text {
                        let ptScale = Self.pictureToPointScale(in: space)
                        let normX: Double
                        let normY: Double
                        if let cid = canvasID?.lowercased(),
                           let cf = canvasesByID[cid]?.frame,
                           cf.width > 0, cf.height > 0 {
                            normX = min(1.0, max(0.0, Double((p.x - cf.minX) / cf.width)))
                            normY = min(1.0, max(0.0, Double((p.y - cf.minY) / cf.height)))
                        } else {
                            normX = min(1.0, max(0.0, Double(p.x / picW)))
                            normY = min(1.0, max(0.0, Double(p.y / picH)))
                        }
                        let resolvedSize: String? = d.textStyle.map { ts in
                            let pts = ts.hasExplicitPixelSize ? (ts.fontSize * ptScale) : ts.fontSize
                            return String(Int(pts.rounded()))
                        }
                        state.upsertFloatingLabel(
                            id: d.id,
                            text: txt,
                            x: normX,
                            y: normY,
                            color: d.textStyle?.colorName ?? d.strokeColor,
                            size: resolvedSize,
                            style: d.textStyle?.styleName,
                            fontName: d.textStyle?.fontName,
                            emphasized: d.textStyle?.emphasized,
                            backing: .off,
                            anchorTopLeft: true,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        )
                    }
                }
            }
        }

        // Re-sync active ink strokes/texts/background so drawing refreshes never wipe ink content.
        syncInkLayerToAppState()
    }

    internal func syncCanvasWindowsToAppState() {
        let space = commandExecutor.coordinateSpace
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let active = canvasWindows.listCanvases()
        let activeIDs = Set(active.map(\.id))
        for existing in state.floatingCanvases where !activeIDs.contains(existing.id) {
            _ = state.closeFloatingCanvas(id: existing.id)
        }
        for c in active {
            let screenRect = CGRect(
                origin: picturePointToScreen(c.frame.origin, in: space),
                size: CGSize(
                    width: c.frame.width * scaleX,
                    height: c.frame.height * scaleY
                )
            )
            state.openFloatingCanvas(id: c.id, title: c.title, screenRect: screenRect)
        }
    }

    private static func pictureToPointScale(in space: DisplayCoordinateSpace) -> CGFloat {
        let raw = CGFloat((space.scaleX + space.scaleY) * 0.5)
        return (raw.isFinite && raw > 0.1) ? raw : 1.0
    }

    private func resolveDesktopAttachmentPID() -> pid_t? {
        if env.frontmostAppProvider != nil || env.frontmostApp != nil {
            let identity = currentFrontmostIdentity()
            guard identity.pid > 0,
                  !ExternalAppTracker.shared.isSelfApp(
                      pid: identity.pid,
                      bundleID: identity.bundleID,
                      name: identity.name
                  ) else {
                return nil
            }
            return identity.pid
        }
        if let active = state.activeExternalAppPID, active > 0,
           !ExternalAppTracker.shared.isSelfApp(pid: active) {
            return active
        }
        let front = currentFrontmostIdentity()
        guard front.pid > 0,
              !ExternalAppTracker.shared.isSelfApp(
                  pid: front.pid,
                  bundleID: front.bundleID,
                  name: front.name
              ) else {
            return nil
        }
        return front.pid
    }

    /// Clears stale desktop-scoped `ink text1` entries across all displays while preserving
    /// non-text ink strokes and `ink text1` entries anchored inside open floating canvases.
    internal func clearDesktopInkTexts() {
        let activeCanvasIDs = Set(canvasWindows.listCanvases().map { $0.id.lowercased() })
        let removed = inkLayer.clearTexts(allDisplays: true) { entry in
            guard let cid = entry.targetCanvasID?.lowercased() else { return false }
            return activeCanvasIDs.contains(cid)
        }
        guard !removed.isEmpty else { return }
        for entry in removed {
            resolvedInkTextContrastByID.removeValue(forKey: entry.id)
            inkTextAttachedPIDByID.removeValue(forKey: entry.id)
        }
        syncInkLayerToAppState()
    }

    internal func syncInkLayerToAppState() {
        let space = commandExecutor.coordinateSpace
        let ptScale = Self.pictureToPointScale(in: space)
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let activeCanvases = canvasWindows.listCanvases()
        let focusedCanvas = canvasWindows.activeCanvas() ?? activeCanvases.last
        let canvasesByID = Dictionary(
            uniqueKeysWithValues: activeCanvases.map { ($0.id.lowercased(), $0) }
        )

        // 1. Sync `ink bg` state (controls per-label automatic fit-content pill backgrounds on `ink text1`;
        //    never renders a fullscreen or full-canvas blackout backdrop).
        state.inkBackgroundOn = inkLayer.background.isOn
        state.inkBackgroundColor = inkLayer.background.color.map { DrawnShapeColor.parse($0) }
        state.inkBackgroundCanvasID = inkLayer.background.isOn ? focusedCanvas?.id : nil

        // 2. Sync ink strokes (remove erased/cut/reset pen strokes, upsert active ones).
        //    Filter strictly by `shape.kind == .pen` so vector shapes explicitly named e.g. `"ink_box"`
        //    are never swept by ink-stroke sync.
        let liveStrokeIDs = Set(
            inkLayer.strokes
                .filter { $0.points.count >= 2 }
                .map { "ink_\($0.id.uuidString.prefix(8).lowercased())" }
        )
        state.drawnShapes.removeAll { shape in
            guard shape.kind == .pen, let sid = shape.shapeID, sid.hasPrefix("ink_") else { return false }
            return !liveStrokeIDs.contains(sid)
        }
        for stroke in inkLayer.strokes where stroke.points.count >= 2 {
            let idKey = "ink_\(stroke.id.uuidString.prefix(8).lowercased())"
            let targetCanvas = stroke.targetCanvasID.flatMap { canvasesByID[$0.lowercased()] }
            if !state.drawnShapes.contains(where: { $0.shapeID == idKey }) {
                state.addShape(DrawnShape(
                    kind: .pen,
                    color: DrawnShapeColor.parse(stroke.color),
                    lineWidth: stroke.lineWidth,
                    points: stroke.points.map { picturePointToScreen($0, in: space) },
                    shapeID: idKey,
                    canvasID: targetCanvas?.id
                ))
            }
        }

        // 3. Sync `ink text1` entries as FloatingLabels with automatic fit-content pill backing.
        let liveTexts = inkLayer.texts
        let liveTextIDs = Set(
            liveTexts.map { "ink_text_\($0.id.uuidString.prefix(8).lowercased())" }
        )
        let liveTextUUIDs = Set(liveTexts.map(\.id))
        if !resolvedInkTextContrastByID.isEmpty {
            resolvedInkTextContrastByID = resolvedInkTextContrastByID.filter { liveTextUUIDs.contains($0.key) }
        }
        if !inkTextAttachedPIDByID.isEmpty {
            inkTextAttachedPIDByID = inkTextAttachedPIDByID.filter { liveTextUUIDs.contains($0.key) }
        }
        state.floatingLabels.removeAll { label in
            label.id.hasPrefix("ink_text_") && !liveTextIDs.contains(label.id)
        }
        let activeDisplayID = inkLayer.activeDisplayID
        for entry in liveTexts {
            let idKey = "ink_text_\(entry.id.uuidString.prefix(8).lowercased())"
            let targetCanvas = entry.targetCanvasID.flatMap { canvasesByID[$0.lowercased()] }
            let normX: Double
            let normY: Double
            if let cf = targetCanvas?.frame, cf.width > 0, cf.height > 0 {
                normX = min(1.0, max(0.0, Double((entry.anchor.x - cf.minX) / cf.width)))
                normY = min(1.0, max(0.0, Double((entry.anchor.y - cf.minY) / cf.height)))
            } else {
                normX = min(1.0, max(0.0, Double(entry.anchor.x / picW)))
                normY = min(1.0, max(0.0, Double(entry.anchor.y / picH)))
            }
            let resolvedContrast: (color: String?, backgroundColor: String?)
            if let cached = resolvedInkTextContrastByID[entry.id] {
                resolvedContrast = cached
            } else {
                let computed = BackdropContrastResolver.resolvePillContrast(
                    entryColor: entry.color,
                    entryBackgroundColor: entry.backgroundColor,
                    backgroundEnabled: entry.backgroundEnabled,
                    explicitBackground: entry.explicitBackground,
                    targetCanvasPresent: targetCanvas != nil,
                    backdropImage: latestBackdropImage,
                    normalizedAnchor: CGPoint(x: normX, y: normY)
                )
                if latestBackdropImage != nil || !entry.backgroundEnabled || entry.explicitBackground || targetCanvas != nil {
                    resolvedInkTextContrastByID[entry.id] = computed
                }
                resolvedContrast = computed
            }
            let resolvedAttachedPID: pid_t?
            if targetCanvas != nil {
                resolvedAttachedPID = nil
            } else if let cachedPID = inkTextAttachedPIDByID[entry.id] {
                resolvedAttachedPID = cachedPID
            } else {
                let pid = resolveDesktopAttachmentPID()
                if let pid {
                    inkTextAttachedPIDByID[entry.id] = pid
                }
                resolvedAttachedPID = pid
            }
            state.upsertFloatingLabel(
                id: idKey,
                text: entry.text,
                x: normX,
                y: normY,
                color: resolvedContrast.color,
                size: entry.fontSize.map { String(Int(($0 * ptScale).rounded())) },
                style: nil,
                fontName: nil,
                emphasized: nil,
                backing: entry.backgroundEnabled ? .dark : .off,
                backgroundColor: resolvedContrast.backgroundColor,
                anchorTopLeft: true,
                canvasID: targetCanvas?.id,
                attachedAppPID: resolvedAttachedPID,
                displayID: (targetCanvas == nil && activeDisplayID != 0) ? activeDisplayID : nil,
                isStreaming: entry.isStreaming
            )
        }
    }
}
