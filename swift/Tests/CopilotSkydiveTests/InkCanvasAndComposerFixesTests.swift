import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CopilotSkydive

final class InkCanvasAndComposerFixesTests: XCTestCase {

    // MARK: - Helpers

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID = 301,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440),
        imageWidth: Int = 1280,
        imageHeight: Int = 720
    ) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: imageWidth,
                height: imageHeight,
                bitsPerComponent: 8,
                bytesPerRow: imageWidth * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.14, green: 0.18, blue: 0.24, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: screenRect.minX,
            originY: screenRect.minY,
            screenWidth: screenRect.width,
            screenHeight: screenRect.height,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [],
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.inkCanvasComposer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @MainActor
    private func makeSession(
        displayID: CGDirectDisplayID = 301,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    ) throws -> (state: AppState, session: DesktopSession, cleanup: () -> Void) {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        let frame = try makeDisplayFrame(displayID: displayID, screenRect: screenRect)
        let env = DesktopEnvironment(captureFrame: { _ in frame })
        let session = DesktopSession(state: state, environment: env)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        return (state, session, cleanup)
    }

    private func parseCommandsFromReply(_ reply: String) -> [SkydiveAppEvent.Command] {
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
        var items = parser.feed(reply)
        items.append(contentsOf: parser.finish())
        return items.compactMap { item in
            if case .command(let cmd) = item { return cmd }
            return nil
        }
    }

    // MARK: - Fix 1: Multi-Point `ink pen down` / `ink pen up` & Eraser / Background

    @MainActor
    func testMultiPointInkPenDownAndUpProjectsToDesktopAndFloatingCanvasAtNonUnitPtScale() async throws {
        // Non-1.0 ptScale fixture: 1280x720 picture -> 2560x1440 screen (ptScale = 2.0)
        let (state, session, cleanup) = try makeSession(
            displayID: 301,
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440)
        )
        defer { cleanup() }

        // 1. Desktop multi-point `ink pen down ...` + `ink pen up` (exact af8de6b2-142841 petal stroke)
        let desktopReply = """
        ink pen down pink 5 523,216 509,197 508,177 514,160 526,154 538,162 544,180 541,200 523,216
        ink pen up
        """
        let desktopCommands = parseCommandsFromReply(desktopReply)
        XCTAssertEqual(desktopCommands.count, 2)

        for cmd in desktopCommands {
            _ = try await session.executeCommandForTesting(cmd)
        }
        session.syncInkLayerToAppState()

        XCTAssertEqual(session.inkLayer.strokes.count, 1)
        let committedDesktopStroke = try XCTUnwrap(session.inkLayer.strokes.first)
        XCTAssertEqual(committedDesktopStroke.points.count, 9)
        XCTAssertEqual(committedDesktopStroke.points[0], CGPoint(x: 523, y: 216))
        XCTAssertEqual(committedDesktopStroke.points[1], CGPoint(x: 509, y: 197))
        XCTAssertEqual(committedDesktopStroke.points[8], CGPoint(x: 523, y: 216))
        XCTAssertEqual(session.inkLayer.cursor.position, CGPoint(x: 523, y: 216))
        XCTAssertNil(session.inkLayer.cursor.activeTool)

        let desktopPenShapes = state.drawnShapes.filter { $0.kind == .pen && $0.canvasID == nil }
        XCTAssertEqual(desktopPenShapes.count, 1)
        let desktopShape = try XCTUnwrap(desktopPenShapes.first)
        let desktopPoints = try XCTUnwrap(desktopShape.points)
        XCTAssertEqual(desktopPoints.count, 9)
        // Verify 2.0x picture-to-screen scaling
        XCTAssertEqual(desktopPoints[0].x, 523 * 2.0, accuracy: 0.5)
        XCTAssertEqual(desktopPoints[0].y, 216 * 2.0, accuracy: 0.5)
        XCTAssertEqual(desktopPoints[1].x, 509 * 2.0, accuracy: 0.5)
        XCTAssertEqual(desktopPoints[1].y, 197 * 2.0, accuracy: 0.5)

        // 2. Open a floating `canvas` and draw a 3-point `ink pen down` + `ink pen up` inside it
        let canvasReply = """
        canvas open id sketch title Sketch 400,100,900,600
        ink pen down pink 5 523,216 509,197 508,177
        ink pen up
        """
        let canvasCommands = parseCommandsFromReply(canvasReply)
        XCTAssertEqual(canvasCommands.count, 3)

        for cmd in canvasCommands {
            _ = try await session.executeCommandForTesting(cmd)
        }
        session.syncCanvasWindowsToAppState()
        session.syncInkLayerToAppState()

        let canvasPenShapes = state.shapes(forCanvas: "sketch").filter { $0.kind == .pen }
        XCTAssertEqual(canvasPenShapes.count, 1)
        let canvasShape = try XCTUnwrap(canvasPenShapes.first)
        let canvasPoints = try XCTUnwrap(canvasShape.points)
        XCTAssertEqual(canvasShape.canvasID, "sketch")
        XCTAssertEqual(canvasPoints.count, 3)
        XCTAssertEqual(canvasPoints[0].x, 523 * 2.0, accuracy: 0.5)
        XCTAssertEqual(canvasPoints[1].x, 509 * 2.0, accuracy: 0.5)
        XCTAssertEqual(canvasPoints[2].x, 508 * 2.0, accuracy: 0.5)
    }

    func testInkPenDownUpAtomicValidationAndMultiPointUpAppendsAllPoints() throws {
        let ink = InkLayer(pictureSize: CGSize(width: 1280, height: 720))

        // Multi-point down + multi-point up appends every point in order and updates cursor to final point
        _ = try ink.execute(InkCommand(
            tool: .pen,
            gesture: .down,
            color: "pink",
            size: 5,
            points: [
                SkydiveAppEvent.Point(x: 100, y: 100),
                SkydiveAppEvent.Point(x: 150, y: 120),
                SkydiveAppEvent.Point(x: 200, y: 140),
            ]
        ))
        XCTAssertEqual(ink.activeTool, .pen)
        XCTAssertEqual(ink.cursor.position, CGPoint(x: 200, y: 140))
        XCTAssertEqual(ink.cursor.activeTool, .pen)

        _ = try ink.execute(InkCommand(
            tool: .pen,
            gesture: .up,
            points: [
                SkydiveAppEvent.Point(x: 240, y: 160),
                SkydiveAppEvent.Point(x: 280, y: 180),
            ]
        ))
        XCTAssertNil(ink.activeTool)
        XCTAssertNil(ink.cursor.activeTool)
        XCTAssertEqual(ink.cursor.position, CGPoint(x: 280, y: 180))
        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(ink.strokes[0].points.count, 5)
        XCTAssertEqual(ink.strokes[0].points.last, CGPoint(x: 280, y: 180))

        // Out-of-bounds point in points[1...] throws atomically without leaving pen stuck down
        XCTAssertThrowsError(try ink.execute(InkCommand(
            tool: .pen,
            gesture: .down,
            color: "cyan",
            size: 4,
            points: [
                SkydiveAppEvent.Point(x: 100, y: 100),
                SkydiveAppEvent.Point(x: 9999, y: 100),
            ]
        ))) { err in
            XCTAssertEqual(err as? DesktopControlError, .absoluteCoordinatesOutOfPicture)
        }
        XCTAssertNil(ink.activeTool, "Failed multi-point down must not leave activeTool stuck down")

        // Relative starting point throws .startWithAbsolutePoint
        XCTAssertThrowsError(try ink.execute(InkCommand(
            tool: .pen,
            gesture: .down,
            points: [SkydiveAppEvent.Point(x: 10, y: 10, relativeX: true, relativeY: true)]
        ))) { err in
            XCTAssertEqual(err as? DesktopControlError, .startWithAbsolutePoint)
        }
    }

    func testMultiPointInkEraserAndBackgroundPreserveAllPoints() throws {
        let ink = InkLayer(pictureSize: CGSize(width: 1280, height: 720))

        // Seed 3 separated strokes
        for x in [100.0, 350.0, 600.0] {
            _ = try ink.execute(InkCommand(
                tool: .pen,
                gesture: .stroke,
                color: "red",
                size: 4,
                points: [
                    SkydiveAppEvent.Point(x: x, y: 200),
                    SkydiveAppEvent.Point(x: x + 20, y: 200),
                ]
            ))
        }
        XCTAssertEqual(ink.strokes.count, 3)

        // Multi-point eraser down erases strokes at BOTH point 1 and point 2
        _ = try ink.execute(InkCommand(
            tool: .eraser,
            gesture: .down,
            points: [
                SkydiveAppEvent.Point(x: 100, y: 200),
                SkydiveAppEvent.Point(x: 350, y: 200),
            ]
        ))
        XCTAssertEqual(ink.strokes.count, 1, "Multi-point eraser down must erase strokes at points 2..N too")
        XCTAssertEqual(ink.cursor.position, CGPoint(x: 350, y: 200))

        // Multi-point eraser up erases final stroke at point 2
        _ = try ink.execute(InkCommand(
            tool: .eraser,
            gesture: .up,
            points: [
                SkydiveAppEvent.Point(x: 450, y: 200),
                SkydiveAppEvent.Point(x: 600, y: 200),
            ]
        ))
        XCTAssertEqual(ink.strokes.count, 0, "Multi-point eraser up must evaluate all trailing points")
        XCTAssertNil(ink.activeTool)
        XCTAssertNil(ink.cursor.activeTool)

        // Multi-point bg down + bg move + bg up commits all points
        _ = try ink.execute(InkCommand(
            tool: .bg,
            gesture: .down,
            color: "white",
            size: 16,
            points: [
                SkydiveAppEvent.Point(x: 120, y: 120),
                SkydiveAppEvent.Point(x: 220, y: 140),
            ]
        ))
        _ = try ink.execute(InkCommand(
            tool: .bg,
            gesture: .move,
            points: [
                SkydiveAppEvent.Point(x: 320, y: 160),
                SkydiveAppEvent.Point(x: 420, y: 180),
            ]
        ))
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .up))

        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(ink.strokes[0].tool, .bg)
        XCTAssertEqual(ink.strokes[0].points.count, 4)
        XCTAssertEqual(ink.strokes[0].points.last, CGPoint(x: 420, y: 180))
    }

    // MARK: - Fix 2: Floating Canvas & Platter Continuous Corner Clipping & Native Shadow

    @MainActor
    func testFloatingCanvasAndPlatterPanelsMaskContinuousCornersAndPreserveClickThroughOverlay() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = DesktopCanvasPanelController(state: state)
        defer { controller.hide() }

        state.openFloatingCanvas(
            id: "board1",
            title: "Sketch",
            screenRect: CGRect(x: 200, y: 160, width: 520, height: 380)
        )
        state.upsertGlassPlatter(
            id: "platter1",
            screenRect: CGRect(x: 120, y: 140, width: 320, height: 180),
            tint: nil,
            cornerRadius: 24
        )
        controller.show()

        // 1. Floating Canvas panel clips its hostingView layer to continuous 20pt corners with native window shadow
        let canvasPanel = try XCTUnwrap(controller.floatingCanvasPanelForTesting(id: "board1"))
        XCTAssertTrue(canvasPanel.hasShadow, "Floating canvas must use native macOS rounded window shadow")
        XCTAssertFalse(canvasPanel.isOpaque)
        XCTAssertEqual(canvasPanel.backgroundColor, .clear)
        XCTAssertTrue(canvasPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(canvasPanel.canBecomeKey)
        XCTAssertFalse(canvasPanel.canBecomeMain)
        let canvasLayer = try XCTUnwrap(canvasPanel.contentView?.layer)
        XCTAssertTrue(canvasLayer.masksToBounds, "Canvas hostingView layer must mask to rounded bounds to eliminate corner spikes")
        XCTAssertEqual(canvasLayer.cornerCurve, .continuous)
        XCTAssertEqual(canvasLayer.cornerRadius, FloatingCanvasWindowView.cornerRadius, accuracy: 0.01)

        // 2. Glass Platter panel clips its hostingView layer to continuous platter cornerRadius with native window shadow
        let platterPanel = try XCTUnwrap(controller.glassPlatterPanelForTesting(id: "platter1"))
        XCTAssertTrue(platterPanel.hasShadow, "Glass platter must use native macOS rounded window shadow")
        XCTAssertTrue(platterPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(platterPanel.canBecomeKey)
        XCTAssertFalse(platterPanel.canBecomeMain)
        let platterLayer = try XCTUnwrap(platterPanel.contentView?.layer)
        XCTAssertTrue(platterLayer.masksToBounds, "Platter hostingView layer must mask to rounded bounds to eliminate corner spikes")
        XCTAssertEqual(platterLayer.cornerCurve, .continuous)
        XCTAssertEqual(platterLayer.cornerRadius, 24.0, accuracy: 0.01)

        // Updating platter corner radius keeps the panel hostingView layer mask synchronized
        state.upsertGlassPlatter(
            id: "platter1",
            screenRect: CGRect(x: 120, y: 140, width: 320, height: 180),
            tint: nil,
            cornerRadius: 16
        )
        let updated = await waitUntil(timeoutSeconds: 1.0) { @MainActor in
            abs((platterPanel.contentView?.layer?.cornerRadius ?? 0) - 16.0) < 0.01
        }
        XCTAssertTrue(updated)
        XCTAssertEqual(platterPanel.contentView?.layer?.cornerCurve, .continuous)
        XCTAssertEqual(platterPanel.contentView?.layer?.masksToBounds, true)

        // 3. Full-screen InkOverlayPanel click-through invariants remain untouched
        let inkPanel = controller.inkOverlayPanelForTesting
        XCTAssertTrue(inkPanel.ignoresMouseEvents, "InkOverlayPanel must remain 100% click-through")
        XCTAssertFalse(inkPanel.hasShadow, "Full-screen InkOverlayPanel must remain shadowless")
        XCTAssertTrue(inkPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(inkPanel.canBecomeKey)
        XCTAssertFalse(inkPanel.canBecomeMain)
        XCTAssertEqual(inkPanel.contentView?.layer?.masksToBounds, false)

        // 4. SkydiveLiquidGlassModifier defaults includeShadow to true while allowing opt-out
        let defaultModifier = SkydiveLiquidGlassModifier()
        XCTAssertTrue(defaultModifier.includeShadow)
        let shadowlessModifier = SkydiveLiquidGlassModifier(cornerRadius: 20, includeShadow: false)
        XCTAssertFalse(shadowlessModifier.includeShadow)
    }

    // MARK: - Fix 3: ComposerPanel Synchronous Expansion on `.workingOrb` -> `.idleCapsule`

    @MainActor
    func testComposerPanelSynchronouslyExpandsFromWorkingOrbToIdleCapsuleWithout116ptClip() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        state.isExpanded = false
        state.isTextComposing = false
        state.isVoiceActive = false
        state.phase = .idle

        let controller = ComposerPanelController(state: state)
        let expectedIdleWidth = ComposerPanelController.Metrics.idleCapsuleWidth + ComposerPanelController.Metrics.padX * 2
        let expectedIdleHeight = ComposerPanelController.Metrics.capsuleHeight
            + ComposerPanelController.Metrics.padTop
            + ComposerPanelController.Metrics.padBottom
        let expectedOrbSize = ComposerPanelController.Metrics.orbCoreDiameter + ComposerPanelController.Metrics.padX * 2

        XCTAssertEqual(expectedIdleWidth, 296, accuracy: 0.01)
        XCTAssertEqual(expectedIdleHeight, 92, accuracy: 0.01)
        XCTAssertEqual(expectedOrbSize, 116, accuracy: 0.01)

        let initialMidX = controller.panelFrame.midX
        let initialMaxY = controller.panelFrame.maxY
        let initialAnchor = controller.currentAnchorTopCenter

        // Exact af8de6b2-142302 sequence:
        // 1. idle -> startVoice (.listening)
        state.isVoiceActive = true
        state.phase = .listening
        XCTAssertEqual(controller.panelFrame.width, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.size.width, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.size.height, expectedOrbSize, accuracy: 0.5)

        // 2. .thinking
        state.phase = .thinking
        XCTAssertEqual(controller.panelFrame.width, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedOrbSize, accuracy: 0.5)

        // 3. User presses Ctrl+Option+Space to stop voice while active turn is still in .thinking
        state.isVoiceActive = false
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .workingOrb)
        XCTAssertEqual(controller.panelFrame.width, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedOrbSize, accuracy: 0.5)

        // 4. .responding -> .working (still 116x116 .workingOrb)
        state.phase = .responding
        state.phase = .working
        XCTAssertEqual(controller.panelFrame.width, expectedOrbSize, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedOrbSize, accuracy: 0.5)

        // 5. completeActiveTurn() sets state.phase = .idle (.workingOrb 116x116 -> .idleCapsule 296x92)
        //    MUST expand synchronously BEFORE any Task.yield() / SwiftUI mount so NSGlassEffectView never clips to 116pt!
        state.phase = .idle

        XCTAssertEqual(
            controller.panelFrame.width,
            expectedIdleWidth,
            accuracy: 0.5,
            "panel.frame must expand synchronously to 296pt on .workingOrb -> .idleCapsule without waiting for an async Task"
        )
        XCTAssertEqual(
            controller.panelFrame.height,
            expectedIdleHeight,
            accuracy: 0.5,
            "panel.frame must settle synchronously to 92pt height on .workingOrb -> .idleCapsule"
        )
        XCTAssertEqual(
            controller.hostingViewFrame.origin.x,
            0,
            accuracy: 0.5
        )
        XCTAssertEqual(
            controller.hostingViewFrame.origin.y,
            0,
            accuracy: 0.5
        )
        XCTAssertEqual(
            controller.hostingViewFrame.width,
            expectedIdleWidth,
            accuracy: 0.5,
            "hostingView.frame must expand synchronously to 296pt alongside panel.frame"
        )
        XCTAssertEqual(
            controller.hostingViewFrame.height,
            expectedIdleHeight,
            accuracy: 0.5
        )
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)
        XCTAssertEqual(controller.currentAnchorTopCenter.x, initialAnchor.x, accuracy: 1e-6)
        XCTAssertEqual(controller.currentAnchorTopCenter.y, initialAnchor.y, accuracy: 1e-6)

        // 6. Verify post-tick async reconciliation preserves exact 296x92 and zero drift
        await Task.yield()
        try? await Task.sleep(nanoseconds: 30_000_000)
        await Task.yield()

        XCTAssertEqual(controller.panelFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedIdleHeight, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.height, expectedIdleHeight, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)

        // 7. Hover remains 100% invariant after synchronous expansion
        let preHoverFrame = controller.panelFrame
        let preHoverHostFrame = controller.hostingViewFrame
        controller.setHoveringForTesting(true)
        XCTAssertEqual(controller.panelFrame, preHoverFrame)
        XCTAssertEqual(controller.hostingViewFrame, preHoverHostFrame)
        controller.setHoveringForTesting(false)
        XCTAssertEqual(controller.panelFrame, preHoverFrame)
        XCTAssertEqual(controller.hostingViewFrame, preHoverHostFrame)
    }

    @MainActor
    func testComposerPanelVisibleExpansionOverridesInFlightShrinkAndKeepsHostingViewInSync() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = ComposerPanelController(state: state)
        controller.show()
        defer { controller.hide() }

        let initialMidX = controller.panelFrame.midX
        let initialMaxY = controller.panelFrame.maxY
        let expectedIdleWidth = ComposerPanelController.Metrics.idleCapsuleWidth + ComposerPanelController.Metrics.padX * 2
        let expectedIdleHeight = ComposerPanelController.Metrics.capsuleHeight
            + ComposerPanelController.Metrics.padTop
            + ComposerPanelController.Metrics.padBottom

        // Expand to composing (356x92), then trigger animated shrink to idleCapsule (296x92)
        state.isTextComposing = true
        state.phase = .composing
        XCTAssertEqual(
            controller.panelFrame.width,
            ComposerPanelController.Metrics.composingMinWidth + ComposerPanelController.Metrics.padX * 2,
            accuracy: 0.5
        )

        state.isTextComposing = false
        state.phase = .idle
        await Task.yield()

        // Immediately jump into .workingBlossom while visible -> per-axis Transition Envelope holds max(296,116) x max(92,116) = 296x116 (zero 116pt clip!)
        state.phase = .working
        XCTAssertEqual(controller.panelFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, 116, accuracy: 0.5)
        XCTAssertNotNil(controller.activeTransitionEnvelopeForTesting)

        // Immediately jump back to .idleCapsule while visible -> reverse Transition Envelope keeps width=296 synchronously & settles cleanly to 296x92
        state.phase = .idle
        XCTAssertEqual(controller.panelFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, 116, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)

        // Wait past the 290ms Transition Envelope window -> settles cleanly to exact 296x92 with zero drift
        let settled = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.activeTransitionEnvelopeForTesting == nil
                && abs(controller.panelFrame.width - expectedIdleWidth) < 0.5
                && abs(controller.panelFrame.height - expectedIdleHeight) < 0.5
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(controller.panelFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, expectedIdleHeight, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.width, expectedIdleWidth, accuracy: 0.5)
        XCTAssertEqual(controller.hostingViewFrame.height, expectedIdleHeight, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)
    }

    // MARK: - Fix 4: Tolerate Redundant Color/Size Tokens on `ink pen up`

    @MainActor
    func testInkPenUpToleratesRedundantColorAndSizeTokensWhileRejectingInvalidSyntax() async throws {
        // 1. Parsing tolerance for redundant color/size tokens on pen up.
        let withColorAndSize = try DesktopCommandSyntax.parseCommandLine(
            "ink pen up blue 5 800,250",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(withColorAndSize.kind, .ink)
        XCTAssertEqual(withColorAndSize.ink?.tool, .pen)
        XCTAssertEqual(withColorAndSize.ink?.gesture, .up)
        XCTAssertEqual(withColorAndSize.ink?.points, [SkydiveAppEvent.Point(x: 800, y: 250)])

        let withColorOnly = try DesktopCommandSyntax.parseCommandLine(
            "ink pen up red 800,250",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(withColorOnly.ink?.gesture, .up)
        XCTAssertEqual(withColorOnly.ink?.points, [SkydiveAppEvent.Point(x: 800, y: 250)])

        let withSizeOnly = try DesktopCommandSyntax.parseCommandLine(
            "ink pen up 5 800,250",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(withSizeOnly.ink?.gesture, .up)
        XCTAssertEqual(withSizeOnly.ink?.points, [SkydiveAppEvent.Point(x: 800, y: 250)])

        let withAttrsNoPoint = try DesktopCommandSyntax.parseCommandLine(
            "ink pen up blue 5",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(withAttrsNoPoint.ink?.gesture, .up)
        XCTAssertTrue(withAttrsNoPoint.ink?.points.isEmpty ?? false)

        let bareUp = try DesktopCommandSyntax.parseCommandLine("ink pen up", pictureBounds: pictureBounds)
        XCTAssertEqual(bareUp.ink?.gesture, .up)
        XCTAssertTrue(bareUp.ink?.points.isEmpty ?? false)

        let pointOnlyUp = try DesktopCommandSyntax.parseCommandLine("ink pen up 800,250", pictureBounds: pictureBounds)
        XCTAssertEqual(pointOnlyUp.ink?.gesture, .up)
        XCTAssertEqual(pointOnlyUp.ink?.points, [SkydiveAppEvent.Point(x: 800, y: 250)])

        let pen2Up = try DesktopCommandSyntax.parseCommandLine("ink pen2 up #ff0000 3.5 800,250", pictureBounds: pictureBounds)
        XCTAssertEqual(pen2Up.ink?.tool, .pen2)
        XCTAssertEqual(pen2Up.ink?.gesture, .up)
        XCTAssertEqual(pen2Up.ink?.points, [SkydiveAppEvent.Point(x: 800, y: 250)])

        // 2. Structural mistakes stay invalidUpSyntax. An unrecognized non-point token is unexpectedInkColor.
        for badLine in [
            "ink pen up 300,200 400,200",
            "ink pen up blue 5 300,200 400,200",
            "ink pen up blue -5 800,250",
            "ink pen up blue 0 800,250",
            "ink pen up 800,250 blue",
            "ink pen up blue red 800,250",
            "ink pen up 5 6 800,250"
        ] {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(badLine, pictureBounds: pictureBounds),
                "Expected invalidUpSyntax for '\(badLine)'"
            ) { error in
                XCTAssertEqual(error as? DesktopControlError, .invalidUpSyntax)
            }
        }
        for badLine in [
            "ink pen up notacolor 800,250",
            "ink eraser up red 800,250"
        ] {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(badLine, pictureBounds: pictureBounds),
                "Expected unexpectedInkColor for '\(badLine)'"
            ) { error in
                XCTAssertEqual(error as? DesktopControlError, .unexpectedInkColor)
            }
        }

        // Out-of-bounds `ink pen up` defers bounds check to execution layer so command batch aborts atomically
        // rather than letting trailing commands execute with the pen stuck down.
        let oobUp = try DesktopCommandSyntax.parseCommandLine("ink pen up 2000,20", pictureBounds: pictureBounds)
        XCTAssertEqual(oobUp.ink?.gesture, .up)
        XCTAssertEqual(oobUp.ink?.points, [SkydiveAppEvent.Point(x: 2000, y: 20)])

        let pressedAfterOOB = SharedLockedBox<[String]>([])
        let (oobState, cleanupOOB) = try makeIsolatedState()
        defer { cleanupOOB() }
        let oobFrame = try makeDisplayFrame()
        let oobEnv = DesktopEnvironment(
            captureFrame: { _ in oobFrame },
            pressKeysAction: { key, _ in
                pressedAfterOOB.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in }
        )
        let oobSession = DesktopSession(
            state: oobState,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: oobEnv
        )
        oobSession.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: oobFrame.geometry))
        oobSession.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        oobSession.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        oobSession.dispatchEventForTesting(.responseCreated)
        oobSession.dispatchEventForTesting(.assistantTextDelta("ink pen down blue 5 500,250\nink pen up 2000,20\npress enter\nstop\n"))
        oobSession.dispatchEventForTesting(.responseDone)
        let oobDone = await waitUntil(timeoutSeconds: 2.0) { @MainActor in !oobSession.isCommandRunnerActive }
        XCTAssertTrue(oobDone)
        XCTAssertTrue(
            pressedAfterOOB.value.isEmpty,
            "Out-of-bounds ink pen up must abort batch at execution time so trailing 'press enter' never fires"
        )

        // `ink bg up` remains strictly zero-argument.
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("ink bg up 800,250", pictureBounds: pictureBounds)) { error in
            XCTAssertEqual(error as? DesktopControlError, .bgUpTakesNoArguments)
        }

        // 3. End-to-end stroke lifecycle: pen lifts cleanly so subsequent `ink pen down` never fails with stuck tool.
        let (_, session, cleanup) = try makeSession()
        defer { cleanup() }
        let reply = """
        ink pen down blue 5 500,250
        ink pen up blue 5 800,250
        ink pen down red 4 100,100
        ink pen up 200,200
        """
        let commands = parseCommandsFromReply(reply)
        XCTAssertEqual(commands.count, 4)
        for cmd in commands {
            _ = try await session.executeCommandForTesting(cmd)
        }
        XCTAssertEqual(session.inkLayer.strokes.count, 2)
        XCTAssertEqual(session.inkLayer.strokes[0].points, [CGPoint(x: 500, y: 250), CGPoint(x: 800, y: 250)])
        XCTAssertEqual(session.inkLayer.strokes[1].points, [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)])
    }
}
