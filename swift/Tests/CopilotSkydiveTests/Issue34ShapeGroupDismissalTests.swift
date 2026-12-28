import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue34ShapeGroupDismissalTests: XCTestCase {

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 800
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
        ctx.setFillColor(red: 0.15, green: 0.20, blue: 0.28, alpha: 1.0)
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
    private func makeSession(
        displayID: CGDirectDisplayID = 101,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
    ) throws -> (state: AppState, session: DesktopSession, panel: DesktopCanvasPanelController, cleanup: () -> Void) {
        _ = NSApplication.shared
        let suiteName = "skydive.test.issue34.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        let frame = try makeDisplayFrame(displayID: displayID, screenRect: screenRect)
        let env = DesktopEnvironment(captureFrame: { _ in frame })
        let session = DesktopSession(state: state, environment: env)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 800)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        let panel = DesktopCanvasPanelController(state: state)
        return (state, session, panel, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @MainActor
    func testShapeGroupHoverCloseDismissalRemovesFromDesktopDrawingOverlayAndNeverResurrects() async throws {
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let (state, session, panel, cleanup) = try makeSession(displayID: 101, screenRect: screenRect)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,340,260 red width 3 id target_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 800,400,70 cyan width 3 id keep_circle", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("line 600,600,780,680 green width 3", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let targetShape = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "target_box" }))
        let hitCenter = CGPoint(x: targetShape.screenBounds.midX, y: targetShape.screenBounds.midY)
        let target = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: hitCenter,
                shapes: state.visibleDesktopShapes,
                labels: state.visibleDesktopLabels,
                displayBounds: screenRect
            )
        )
        guard case .shapeGroup(let key, let ids, _) = target else {
            return XCTFail("Expected .shapeGroup hit target for target_box")
        }
        XCTAssertEqual(key, "id:target_box")
        XCTAssertEqual(ids, [targetShape.id])

        // Trigger the exact hover-close `×` dismissal path on DesktopCanvasPanelController.
        panel.dismissInkCloseTargetForTesting(target)

        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == "target_box" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "target_box" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_circle" }))

        // Draw another shape and repeatedly re-sync canonical overlay -> AppState: zero zombie resurrection.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("rect 420,120,560,220 yellow id new_rect", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(
            state.drawnShapes.contains(where: { $0.shapeID == "target_box" }),
            "Dismissed .shapeGroup must never resurrect on subsequent syncDrawingOverlayToAppState() calls"
        )
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "target_box" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_circle" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "new_rect" }))
        XCTAssertEqual(state.drawnShapes.count, 3) // keep_circle, auto-id line, new_rect
    }

    @MainActor
    func testShapeGroupHoverCloseDismissalRemovesInkLayerPenStrokeAndNeverResurrects() async throws {
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let (state, session, panel, cleanup) = try makeSession(displayID: 101, screenRect: screenRect)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen red 5 120,140 260,200 320,240", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen2 blue 4 700,500 840,560", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 420,120,540,220 orange id vector_box", pictureBounds: pictureBounds)
        )
        // Also verify a vector drawing whose ID starts with "ink_" is disambiguated from ink strokes in canonical storage.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("rect 440,240,560,320 purple id ink_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes.count, 2)
        let penShapes = state.drawnShapes.filter { $0.kind == .pen }
        XCTAssertEqual(penShapes.count, 2)
        let firstPen = try XCTUnwrap(penShapes.first)
        let firstPenSyncID = try XCTUnwrap(firstPen.shapeID)
        XCTAssertTrue(firstPenSyncID.hasPrefix("ink_"))

        let hitPoint = CGPoint(x: firstPen.screenBounds.midX, y: firstPen.screenBounds.midY)
        let target = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: hitPoint,
                shapes: state.visibleDesktopShapes,
                labels: [],
                displayBounds: screenRect
            )
        )
        panel.dismissInkCloseTargetForTesting(target)

        XCTAssertEqual(session.inkLayer.strokes.count, 1)
        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == firstPenSyncID }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "vector_box" }))
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "ink_box" }))

        // Dismiss the vector shape named "ink_box" via onShapeGroupDismissed directly -> falls through from inkLayer to drawingOverlay.
        state.onShapeGroupDismissed?(Set(["ink_box"]))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "ink_box" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "vector_box" }))

        // Subsequent ink command & repeated syncs must keep both dismissed items permanently removed.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen3 green 4 900,140 1020,210", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes.count, 2) // second original stroke + new green stroke
        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == firstPenSyncID }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "ink_box" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "vector_box" }))
    }

    @MainActor
    func testShapeGroupDismissalRespectsMultiDisplayIsolationAndZeroResurrectionAcrossDisplaySwitches() async throws {
        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202
        let screen1 = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let screen2 = CGRect(x: 1512, y: 0, width: 1920, height: 1080)

        let (state, session, panel, cleanup) = try makeSession(displayID: display1, screenRect: screen1)
        defer { cleanup() }

        // Display 1: draw "shared_box", "keep_d1", and a Display 1 ink stroke.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,320,240 red id shared_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 900,450,60 green id keep_d1", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen magenta 4 160,400 300,460", pictureBounds: pictureBounds)
        )

        // Display 2: draw another "shared_box" (same ID on a distinct display) and a Display 2 ink stroke.
        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: screen2)
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame2.geometry))

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 200,150,480,320 blue id shared_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 4 500,300 650,360", pictureBounds: pictureBounds)
        )

        // Switch back to Display 1 and sync.
        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screen1)
        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.syncDrawingOverlayToAppStateForTesting()

        let d1Box = try XCTUnwrap(state.shapes(forDisplay: display1).first(where: { $0.shapeID == "shared_box" }))
        let d1PenInitial = try XCTUnwrap(state.shapes(forDisplay: display1).first(where: { $0.kind == .pen }))
        let d1PenSyncID = try XCTUnwrap(d1PenInitial.shapeID)

        // Dismiss Display 1's "shared_box", then hover-hit and dismiss Display 1's pen stroke.
        panel.dismissInkCloseTargetForTesting(.shapeGroup(key: "id:shared_box", shapeIDs: [d1Box.id], bounds: d1Box.screenBounds))
        let d1PenLive = try XCTUnwrap(state.shapes(forDisplay: display1).first(where: { $0.shapeID == d1PenSyncID }))
        panel.dismissInkCloseTargetForTesting(.shapeGroup(key: "id:\(d1PenSyncID)", shapeIDs: [d1PenLive.id], bounds: d1PenLive.screenBounds))

        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: display1).contains(where: { $0.id == "shared_box" }))
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: display1).isEmpty)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).contains(where: { $0.id == "keep_d1" }))

        // Display 2's identically named "shared_box" and pen stroke must remain untouched.
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display2).contains(where: { $0.id == "shared_box" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display2).count, 1)

        // Round-trip Display 1 -> Display 2 -> Display 1 with syncs on every hop.
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame2.geometry))
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(state.shapes(forDisplay: display2).contains(where: { $0.shapeID == "shared_box" }))
        XCTAssertEqual(state.shapes(forDisplay: display2).filter { $0.kind == .pen }.count, 1)

        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(
            state.shapes(forDisplay: display1).contains(where: { $0.shapeID == "shared_box" }),
            "Display 1 dismissed shape must not resurrect after Display 1 -> Display 2 -> Display 1 switch"
        )
        XCTAssertFalse(
            state.drawnShapes.contains(where: { $0.shapeID == d1PenSyncID }),
            "Display 1 dismissed pen stroke must not resurrect after Display 1 -> Display 2 -> Display 1 switch"
        )
        XCTAssertEqual(state.shapes(forDisplay: display1).map(\.shapeID), ["keep_d1"])
        XCTAssertTrue(state.shapes(forDisplay: display2).contains(where: { $0.shapeID == "shared_box" }))
    }

    @MainActor
    func testMultiShapeGroupDismissalRemovesAllMemberShapesFromCanonicalStorage() async throws {
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let (state, session, panel, cleanup) = try makeSession(displayID: 101, screenRect: screenRect)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 120,120,300,240 red id group_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("line 140,160,280,220 red id group_line", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("arc 850,420,80,0,180 cyan id keep_arc", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Tag both projected shapes into a shared hover-close group.
        for idx in state.drawnShapes.indices {
            if state.drawnShapes[idx].shapeID == "group_box" || state.drawnShapes[idx].shapeID == "group_line" {
                state.drawnShapes[idx].group = "diagram_cluster"
            }
        }

        let boxShape = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "group_box" }))
        let lineShape = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "group_line" }))
        let hit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: boxShape.screenBounds.midX, y: boxShape.screenBounds.midY),
                shapes: state.visibleDesktopShapes,
                labels: [],
                displayBounds: screenRect
            )
        )
        guard case .shapeGroup(let key, let ids, _) = hit else {
            return XCTFail("Expected .shapeGroup for grouped shapes")
        }
        XCTAssertEqual(key, "group:diagram_cluster")
        XCTAssertEqual(Set(ids), Set([boxShape.id, lineShape.id]))

        panel.dismissInkCloseTargetForTesting(hit)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "group_box" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 101).contains(where: { $0.id == "group_line" }))
        XCTAssertEqual(state.drawnShapes.map(\.shapeID), ["keep_arc"])
    }

    @MainActor
    func testDirectOnShapeGroupDismissedUnidirectionallyPrunesCanonicalAndReprojectsAppState() async throws {
        let (state, session, _, cleanup) = try makeSession(displayID: 101)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,260,220 red id hero_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 500,300,50 blue id hero_circle", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(Set(state.drawnShapes.compactMap(\.shapeID)), Set(["hero_box", "hero_circle"]))

        // Calling onShapeGroupDismissed directly (without pre-mutating AppState) updates canonical storage
        // and immediately re-projects AppState.
        state.onShapeGroupDismissed?(Set(["hero_box"]))

        XCTAssertEqual(state.drawnShapes.compactMap(\.shapeID), ["hero_circle"])
        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: 101).map(\.id), ["hero_circle"])

        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.drawnShapes.compactMap(\.shapeID), ["hero_circle"])
    }
}
