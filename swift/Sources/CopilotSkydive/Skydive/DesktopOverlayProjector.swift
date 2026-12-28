import AppKit
import CoreGraphics
import Foundation

// MARK: - Canonical Overlay / Canvas / Ink -> AppState Unidirectional Projector

extension DesktopSession {

    // MARK: - AppState Dismissal & Drag Callbacks

    internal func wireOverlayAppStateCallbacks() {
        state.onFloatingLabelDismissed = { [weak self] labelID in
            guard let self else { return }
            if self.inkLayer.removeText(matchingSyncID: labelID) {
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

        state.onClearDesktopAnnotations = { [weak self] in
            self?.clearDesktopAnnotationsByUser()
        }

        state.onDoubleEscape = { [weak self] in
            _ = self?.handleDoubleEscape()
        }

        state.onGlassPlatterDismissed = { [weak self] platterID, removedLabelIDs in
            self?.handleGlassPlatterDismissed(platterID: platterID, removedLabelIDs: removedLabelIDs)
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
                if !self.inkLayer.updateTextAnchor(matchingSyncID: moved.id, anchor: picPoint) {
                    _ = self.drawingOverlay.updateLabelOrigin(id: moved.id, origin: picPoint)
                }
            }
        }

        state.onFloatingCanvasCleared = { [weak self] canvasID in
            guard let self else { return }
            let removedTextIDs = self.clearCanonicalCanvasContents(canvasIDs: [canvasID.lowercased()])
            self.cleanupClearedCanvasTextCaches(removedTextIDs)
            self.syncDrawingOverlayToAppState()
        }

        state.onFloatingCanvasClosed = { [weak self] canvasID in
            guard let self else { return }
            let key = canvasID.lowercased()
            _ = self.canvasWindows.removeCanvas(id: key)
            let removedTextIDs = self.clearCanonicalCanvasContents(canvasIDs: [key])
            self.cleanupClearedCanvasTextCaches(removedTextIDs)
            self.syncDrawingOverlayToAppState()
        }

        state.onFloatingCanvasMoved = { [weak self] canvasID, newScreenRect in
            guard let self else { return }
            let currentSpace = self.commandExecutor.coordinateSpace
            let currentDisplayID = self.currentEffectiveDisplayID()
            let center = CGPoint(x: newScreenRect.midX, y: newScreenRect.midY)

            let candidateDisplays: [DisplayDescriptor] = {
                if let customProvider = self.onlineDisplaysProvider {
                    return customProvider()
                }
                if currentSpace.screenBounds.contains(center) {
                    return []
                }
                return DisplayDescriptor.currentOnlineDisplays()
            }()

            let targetSpace: DisplayCoordinateSpace
            let targetDisplayID: CGDirectDisplayID
            if let matched = candidateDisplays.first(where: { $0.bounds.contains(center) }) {
                targetDisplayID = matched.displayID
                if matched.displayID == currentDisplayID
                    || (abs(matched.bounds.minX - currentSpace.screenBounds.minX) < 1.0
                        && abs(matched.bounds.minY - currentSpace.screenBounds.minY) < 1.0
                        && abs(matched.bounds.width - currentSpace.screenBounds.width) < 1.0
                        && abs(matched.bounds.height - currentSpace.screenBounds.height) < 1.0) {
                    targetSpace = currentSpace
                } else {
                    let pixelSize = ScreenCaptureManager.computeCapturePixelSize(
                        logicalWidth: Int(matched.bounds.width.rounded()),
                        logicalHeight: Int(matched.bounds.height.rounded()),
                        backingScale: matched.backingScaleFactor,
                        targetMaxWidth: self.config.captureMaxWidth
                    )
                    targetSpace = DisplayCoordinateSpace(
                        frameWidth: Double(max(1, pixelSize.width)),
                        frameHeight: Double(max(1, pixelSize.height)),
                        screenBounds: matched.bounds
                    )
                }
            } else {
                targetDisplayID = currentDisplayID
                targetSpace = currentSpace
            }

            let scaleX = CGFloat(max(1e-6, targetSpace.scaleX))
            let scaleY = CGFloat(max(1e-6, targetSpace.scaleY))
            let picOrigin = CoordinateResolver.cgPointToFramePixel(newScreenRect.origin, in: targetSpace)
            let picRect = CGRect(
                x: picOrigin.x,
                y: picOrigin.y,
                width: newScreenRect.width / scaleX,
                height: newScreenRect.height / scaleY
            )
            if let previousCanvas = self.canvasWindows.updateCanvasFrame(
                id: canvasID,
                frame: picRect,
                displayID: targetDisplayID != 0 ? targetDisplayID : nil
            ) {
                self.inkLayer.migrateCanvasInk(
                    canvasID: canvasID,
                    fromFrame: previousCanvas.frame,
                    toFrame: picRect,
                    toDisplayID: targetDisplayID
                )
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

    internal func handleDrawingCommand(_ command: SkydiveAppEvent.Command) throws -> String {
        try Task.checkCancellation()
        let target: DesktopDrawingOverlay.Target = {
            if let cid = command.placement?.canvasID, !cid.isEmpty {
                return .canvas(cid.lowercased())
            }
            return .desktop
        }()
        let summary = try drawingOverlay.apply(command: command, target: target)
        if command.kind == .annotationsClear && target == .desktop {
            inkLayer.reset()
            state.requestNarrationInterrupt(.clearCommand)
            resolvedInkTextContrastByID.removeAll()
            inkTextAttachedPIDByID.removeAll()
            replyState.activeStreamingInkText = nil
            replyState.dismissedStreamingText1 = false
        }
        syncDrawingOverlayToAppState()
        return summary
    }

    internal nonisolated func currentEffectiveDisplayID() -> CGDirectDisplayID {
        let drawingDisplay = drawingOverlay.currentActiveDisplayID()
        if drawingDisplay != 0 { return drawingDisplay }
        let inkDisplay = inkLayer.currentActiveDisplayID()
        if inkDisplay != 0 { return inkDisplay }
        return canvasWindows.currentActiveDisplayID()
    }

    private nonisolated static func canvasContaining(
        points: [CGPoint],
        activeCanvases: [DesktopCanvasWindows.Canvas],
        focusedCanvas: DesktopCanvasWindows.Canvas?
    ) -> DesktopCanvasWindows.Canvas? {
        guard let first = points.first else { return nil }
        // Prefer the canvas containing the stroke's starting anchor point; otherwise require
        // an actual stroke vertex inside the canvas (never loose boundingRect intersection).
        if let owner = canvasContaining(point: first, activeCanvases: activeCanvases, focusedCanvas: focusedCanvas) {
            return owner
        }
        if let focused = focusedCanvas, points.contains(where: { focused.frame.contains($0) }) {
            return focused
        }
        return activeCanvases.last { canvas in
            points.contains(where: { canvas.frame.contains($0) })
        }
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
            guard !absPoints.isEmpty else {
                if ink.tool == .bg, ink.gesture == .down {
                    return Self.canvasContaining(
                        point: inkLayer.cursor.position,
                        activeCanvases: activeCanvases,
                        focusedCanvas: focusedCanvas
                    )?.id.lowercased()
                }
                return nil
            }
            return Self.canvasContaining(
                points: absPoints,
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

    @discardableResult
    private nonisolated func clearCanonicalCanvasContents(canvasIDs: Set<String>, clearAllCanvasDrawings: Bool = false) -> [UUID] {
        if clearAllCanvasDrawings {
            drawingOverlay.clearAllCanvases()
        } else {
            for id in canvasIDs {
                drawingOverlay.clearAll(target: .canvas(id))
            }
        }
        guard !canvasIDs.isEmpty else { return [] }
        _ = inkLayer.removeStrokes(allDisplays: true) { stroke in
            guard let cid = stroke.targetCanvasID?.lowercased() else { return false }
            return canvasIDs.contains(cid)
        }
        let removedTexts = inkLayer.clearTexts(allDisplays: true) { entry in
            guard let cid = entry.targetCanvasID?.lowercased() else { return true }
            return !canvasIDs.contains(cid)
        }
        return removedTexts.map(\.id)
    }

    private func cleanupClearedCanvasTextCaches(_ removedTextIDs: [UUID]) {
        for textID in removedTextIDs {
            resolvedInkTextContrastByID.removeValue(forKey: textID)
            inkTextAttachedPIDByID.removeValue(forKey: textID)
            if replyState.activeStreamingInkText?.id == textID {
                replyState.activeStreamingInkText = nil
            }
        }
    }

    internal func handleCanvasCommand(_ command: SkydiveAppEvent.Command) throws -> String {
        try Task.checkCancellation()
        let activeCanvasesBefore = canvasWindows.listCanvases()
        let effectiveDisplayID = currentEffectiveDisplayID()
        let summary = try canvasWindows.handle(command: command, activeDisplayID: effectiveDisplayID)

        // `canvas.list` is strictly read-only and must never trigger HUD re-projection or mutate overlays.
        if command.kind == .canvasList {
            return summary
        }

        var removedTextIDs: [UUID] = []
        if command.kind == .canvas {
            let operation = command.canvasOperation ?? .open
            let rawID = (command.placement?.canvasID ?? command.placement?.id)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            switch operation {
            case .clear:
                if let id = rawID, !id.isEmpty {
                    removedTextIDs = clearCanonicalCanvasContents(canvasIDs: [id])
                } else {
                    let allIDs = Set(activeCanvasesBefore.map { $0.id.lowercased() })
                    removedTextIDs = clearCanonicalCanvasContents(canvasIDs: allIDs, clearAllCanvasDrawings: true)
                }
            case .close:
                if let id = rawID, !id.isEmpty {
                    removedTextIDs = clearCanonicalCanvasContents(canvasIDs: [id])
                }
            default:
                break
            }
        }

        cleanupClearedCanvasTextCaches(removedTextIDs)
        state.withOverlayUpdates {
            syncCanvasWindowsToAppState()
            syncDrawingOverlayToAppState()
        }
        return summary
    }

    internal func handleInkCommand(_ ink: SkydiveAppEvent.Ink) throws -> String {
        try Task.checkCancellation()
        let activeDisplayID = inkLayer.currentActiveDisplayID()
        let activeCanvases = canvasWindows.listCanvases(forDisplay: activeDisplayID)
        let focusedCanvas = canvasWindows.activeCanvas(forDisplay: activeDisplayID) ?? activeCanvases.last
        let canvasFrames = activeCanvases.map(\.frame)
        let targetCanvasID = resolveInkTargetCanvasID(
            for: ink,
            activeCanvases: activeCanvases,
            focusedCanvas: focusedCanvas
        )
        let resolvePasteCanvasID: (([CGPoint]) -> String?)? = (ink.tool == .selection && ink.gesture == .paste)
            ? { shiftedPoints in
                Self.canvasContaining(
                    points: shiftedPoints,
                    activeCanvases: activeCanvases,
                    focusedCanvas: focusedCanvas
                )?.id.lowercased()
            }
            : nil
        let streamingID = consumeFinalizingStreamingInkTextID()
        defer { syncInkLayerToAppState() }
        if ink.tool == .text1, let streamingID {
            return try inkLayer.finalizeStreamingText1(
                id: streamingID, command: ink, canvasFrames: canvasFrames, targetCanvasID: targetCanvasID
            )
        }
        return try inkLayer.execute(
            ink, canvasFrames: canvasFrames, targetCanvasID: targetCanvasID, resolvePasteCanvasID: resolvePasteCanvasID
        )
    }

    @discardableResult
    internal func projectStreamingInkText1(
        id: UUID,
        preview: DesktopCommandSyntax.PartialInkText1Preview
    ) -> Bool {
        let activeDisplayID = inkLayer.currentActiveDisplayID()
        let activeCanvases = canvasWindows.listCanvases(forDisplay: activeDisplayID)
        let focusedCanvas = canvasWindows.activeCanvas(forDisplay: activeDisplayID) ?? activeCanvases.last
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

    internal func handleGlassPlatterDismissed(platterID: String, removedLabelIDs: [String]) {
        let result = drawingOverlay.removePlatterAndContainedLabels(id: platterID)
        var removedAny = result.removed

        for labelID in removedLabelIDs {
            if inkLayer.removeText(matchingSyncID: labelID) {
                removedAny = true
                if let active = replyState.activeStreamingInkText,
                   "ink_text_\(active.id.uuidString.prefix(8).lowercased())" == labelID.lowercased() {
                    replyState.activeStreamingInkText = nil
                    replyState.dismissedStreamingText1 = true
                }
            } else if drawingOverlay.removeDrawing(id: labelID) {
                removedAny = true
            }
        }

        if let platterRect = result.platterRect,
           let target = result.target,
           target.isDesktopTarget {
            let targetDisplayID: CGDirectDisplayID = {
                if case .display(let id) = target { return id }
                return 0
            }()
            let expandedPlatter = platterRect.insetBy(dx: -4, dy: -4)
            let removedInkTexts = inkLayer.clearTexts(forDisplay: targetDisplayID, allDisplays: false) { entry in
                guard entry.targetCanvasID == nil else { return true }
                guard expandedPlatter.contains(entry.anchor) else { return true }
                let enclosedByOther = result.otherPlatterRects.contains {
                    $0.insetBy(dx: -4, dy: -4).contains(entry.anchor)
                }
                return enclosedByOther
            }
            if !removedInkTexts.isEmpty {
                removedAny = true
                for entry in removedInkTexts {
                    resolvedInkTextContrastByID.removeValue(forKey: entry.id)
                    inkTextAttachedPIDByID.removeValue(forKey: entry.id)
                    if replyState.activeStreamingInkText?.id == entry.id {
                        replyState.activeStreamingInkText = nil
                        replyState.dismissedStreamingText1 = true
                    }
                }
            }
        }

        if removedAny {
            syncDrawingOverlayToAppState()
        }
    }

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
    }

    /// Builds a compact description of currently visible annotations & canvases.
    public func buildVisibleOverlayContext() -> String {
        let drawings = drawingOverlay.allDrawings(for: .desktop)
        let canvases = canvasWindows.listCanvases(forDisplay: currentEffectiveDisplayID())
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

    internal nonisolated static func isInkStrokeShape(_ shape: DrawnShape) -> Bool {
        guard shape.kind == .pen,
              let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return sid.hasPrefix("ink_")
    }

    internal nonisolated static func isInkTextLabel(_ label: FloatingLabel) -> Bool {
        label.source == .ink
    }

    private nonisolated static func targetSortKey(_ target: DesktopDrawingOverlay.Target) -> (Int, UInt32, String) {
        switch target {
        case .desktop:
            return (0, 0, "")
        case .display(let id):
            return (1, id, "")
        case .canvas(let id):
            return (2, 0, id.lowercased())
        }
    }

    internal func syncDrawingOverlayToAppStateForTesting() {
        syncDrawingOverlayToAppState()
    }

    private func buildDesiredDrawingOverlayProjection() -> (
        shapes: [DrawnShape],
        labels: [FloatingLabel],
        platters: [GlassPlatter]
    ) {
        let space = commandExecutor.coordinateSpace
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let ptScale = Self.pictureToPointScale(in: space)
        let allByTarget = drawingOverlay.allTargetsAndDrawings()
        let sortedTargets = allByTarget.keys.sorted { Self.targetSortKey($0) < Self.targetSortKey($1) }
        let canvasesByID = Dictionary(
            uniqueKeysWithValues: canvasWindows.listCanvases().map { ($0.id.lowercased(), $0) }
        )

        let activeDisplayID = drawingOverlay.activeDisplayID
        var desiredShapes: [DrawnShape] = []
        var desiredLabels: [FloatingLabel] = []
        var desiredPlatters: [GlassPlatter] = []

        for target in sortedTargets {
            guard let drawings = allByTarget[target] else { continue }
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
                        desiredShapes.append(DrawnShape(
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
                        desiredShapes.append(DrawnShape(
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
                        desiredShapes.append(DrawnShape(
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
                        desiredShapes.append(DrawnShape(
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
                        desiredShapes.append(DrawnShape(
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
                        let normalizedID = d.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        desiredPlatters.append(GlassPlatter(
                            id: normalizedID,
                            screenRect: screenRect,
                            tint: tintSource.map { DrawnShapeColor.parse($0) },
                            cornerRadius: d.cornerRadius,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .label:
                    if let p = d.rect?.origin ?? d.points.first, let txt = d.text {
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
                        if let projected = AppState.makeProjectedFloatingLabel(
                            id: d.id,
                            text: txt,
                            x: normX,
                            y: normY,
                            color: d.textStyle?.colorName ?? d.strokeColor,
                            size: resolvedSize,
                            style: d.textStyle?.styleName,
                            fontName: d.textStyle?.fontName,
                            emphasized: d.textStyle?.emphasized ?? false,
                            backing: .off,
                            anchorTopLeft: true,
                            canvasID: canvasID,
                            displayID: targetDisplayID,
                            source: .drawing
                        ) {
                            desiredLabels.append(projected)
                        }
                    }
                }
            }
        }

        return (desiredShapes, desiredLabels, desiredPlatters)
    }

    internal func syncDrawingOverlayToAppState() {
        let drawing = buildDesiredDrawingOverlayProjection()
        let ink = buildDesiredInkProjection()

        state.withOverlayUpdates {
            state.inkBackgroundOn = ink.backgroundOn
            state.inkBackgroundColor = ink.backgroundColor
            state.inkBackgroundCanvasID = ink.backgroundCanvasID

            state.reconcileShapes(drawing.shapes + ink.strokes)
            state.reconcileFloatingLabels(drawing.labels + ink.labels)
            state.reconcileGlassPlatters(drawing.platters)
        }
    }

    internal func syncCanvasWindowsToAppState() {
        state.withOverlayUpdates { projectCanvasWindows() }
    }

    private func projectCanvasWindows() {
        let space = commandExecutor.coordinateSpace
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let active = canvasWindows.listCanvases()
        let activeIDs = Set(active.map(\.id))
        for existing in state.floatingCanvases where !activeIDs.contains(existing.id) {
            _ = state.closeFloatingCanvas(id: existing.id, notifyCanonical: false)
        }
        let currentDisplayID = currentEffectiveDisplayID()
        for c in active {
            let belongsToCurrentDisplay = (currentDisplayID == 0 || c.displayID == 0 || c.displayID == currentDisplayID)
            let alreadyProjected = state.floatingCanvases.contains(where: { $0.id == c.id })
            let screenRect: CGRect? = (belongsToCurrentDisplay || !alreadyProjected)
                ? CGRect(
                    origin: picturePointToScreen(c.frame.origin, in: space),
                    size: CGSize(
                        width: c.frame.width * scaleX,
                        height: c.frame.height * scaleY
                    )
                )
                : nil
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

    private func buildDesiredInkProjection() -> (
        strokes: [DrawnShape],
        labels: [FloatingLabel],
        backgroundOn: Bool,
        backgroundColor: DrawnShapeColor?,
        backgroundCanvasID: String?
    ) {
        let space = commandExecutor.coordinateSpace
        let ptScale = Self.pictureToPointScale(in: space)
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let activeDisplayID = inkLayer.activeDisplayID
        let activeCanvases = canvasWindows.listCanvases(forDisplay: activeDisplayID)
        let focusedCanvas = canvasWindows.activeCanvas(forDisplay: activeDisplayID) ?? activeCanvases.last
        let canvasesByID = Dictionary(
            uniqueKeysWithValues: activeCanvases.map { ($0.id.lowercased(), $0) }
        )

        // 1. `ink bg` state (controls per-label automatic fit-content pill backgrounds on `ink text1`;
        //    never renders a fullscreen or full-canvas blackout backdrop).
        let bgOn = inkLayer.background.isOn
        let bgColor = inkLayer.background.color.map { DrawnShapeColor.parse($0) }
        let bgCanvasID = bgOn ? focusedCanvas?.id : nil

        // 2. Project active ink strokes including 1-point dots (`!stroke.points.isEmpty`).
        var desiredStrokes: [DrawnShape] = []
        let liveStrokes = inkLayer.strokes
        desiredStrokes.reserveCapacity(liveStrokes.count)
        for stroke in liveStrokes where !stroke.points.isEmpty {
            let idKey = "ink_\(stroke.id.uuidString.prefix(8).lowercased())"
            let targetCanvas = stroke.targetCanvasID.flatMap { canvasesByID[$0.lowercased()] }
            desiredStrokes.append(DrawnShape(
                kind: .pen,
                color: DrawnShapeColor.parse(stroke.color),
                lineWidth: stroke.lineWidth,
                points: stroke.points.map { picturePointToScreen($0, in: space) },
                shapeID: idKey,
                canvasID: targetCanvas?.id,
                displayID: (targetCanvas == nil && activeDisplayID != 0) ? activeDisplayID : nil
            ))
        }

        // 3. Project `ink text1` entries as FloatingLabels with automatic fit-content pill backing.
        let liveTexts = inkLayer.texts
        let liveTextUUIDs = Set(liveTexts.map(\.id))
        if !resolvedInkTextContrastByID.isEmpty {
            resolvedInkTextContrastByID = resolvedInkTextContrastByID.filter { liveTextUUIDs.contains($0.key) }
        }
        if !inkTextAttachedPIDByID.isEmpty {
            inkTextAttachedPIDByID = inkTextAttachedPIDByID.filter { liveTextUUIDs.contains($0.key) }
        }

        var desiredLabels: [FloatingLabel] = []
        desiredLabels.reserveCapacity(liveTexts.count)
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
            if let projected = AppState.makeProjectedFloatingLabel(
                id: idKey,
                text: entry.text,
                x: normX,
                y: normY,
                color: resolvedContrast.color,
                size: entry.fontSize.map { String(Int(($0 * ptScale).rounded())) },
                style: nil,
                fontName: nil,
                emphasized: false,
                backing: entry.backgroundEnabled ? .dark : .off,
                backgroundColor: resolvedContrast.backgroundColor,
                anchorTopLeft: true,
                canvasID: targetCanvas?.id,
                attachedAppPID: resolvedAttachedPID,
                displayID: (targetCanvas == nil && activeDisplayID != 0) ? activeDisplayID : nil,
                isStreaming: entry.isStreaming,
                source: .ink
            ) {
                desiredLabels.append(projected)
            }
        }

        return (desiredStrokes, desiredLabels, bgOn, bgColor, bgCanvasID)
    }

    internal func syncInkLayerToAppState() {
        // Delegate to the single unified incremental projection so ink-only and full syncs are
        // strictly confluent and idempotent across additions, deletions, and capacity boundaries,
        // while preserving all untouched shape UUIDs and emitting zero redundant updates.
        syncDrawingOverlayToAppState()
    }
}
