import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CopilotSkydive

final class Issue75StableOverlayDiffTests: XCTestCase {

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID = 751,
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
        ctx.setFillColor(red: 0.16, green: 0.19, blue: 0.25, alpha: 1.0)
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
        displayID: CGDirectDisplayID = 751,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    ) throws -> (state: AppState, session: DesktopSession, cleanup: () -> Void) {
        _ = NSApplication.shared
        let suiteName = "skydive.test.issue75.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
        let frame = try makeDisplayFrame(
            displayID: displayID,
            screenRect: screenRect,
            imageWidth: 1280,
            imageHeight: 720
        )
        let env = DesktopEnvironment(captureFrame: { _ in frame })
        let session = DesktopSession(state: state, environment: env)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        session.canvasWindows.pictureSize = CGSize(width: 1280, height: 720)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        session.canvasWindows.setActiveDisplay(displayID)
        return (state, session, { defaults.removePersistentDomain(forName: suiteName) })
    }

    // MARK: - 1. Stable Node Identity, Zero Flicker, Zero Replay

    @MainActor
    func testAppendingNewShapePreservesExistingShapeUUIDsAnimationStateLabelsAndPlatters() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // Seed Turn 15 primitives: vector box, line, platter, vector label, two ink pen strokes, and an ink text1 pill.
        let seedLines = [
            "box 100,100,260,220 red width 4 id seed_box",
            "line 300,120,460,200 green width 3 id seed_line",
            "platter 600,100,980,260 tint black radius 18 id seed_platter",
            "label 620,120 white style body id seed_label : Existing Note",
            "ink pen down pink 6 420,240 440,210 460,240",
            "ink pen up",
            "ink pen down orange 5 480,260 510,230 540,260",
            "ink pen up",
            "ink text1 white 24 620,200:Flower ready"
        ]
        for line in seedLines {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.drawnShapes.count, 4) // seed_box, seed_line, 2 pen strokes
        XCTAssertEqual(state.floatingLabels.count, 2) // seed_label, ink text1
        XCTAssertEqual(state.glassPlatters.count, 1) // seed_platter

        struct ShapeSnapshot: Equatable {
            let id: UUID
            let animationDelay: Double
            let createdAt: Date
        }
        let beforeSnapshots: [String: ShapeSnapshot] = Dictionary(
            uniqueKeysWithValues: state.drawnShapes.compactMap { s in
                guard let sid = s.shapeID else { return nil }
                return (sid, ShapeSnapshot(id: s.id, animationDelay: s.animationDelay, createdAt: s.createdAt))
            }
        )
        XCTAssertEqual(beforeSnapshots.count, 4)
        let beforeLabels = state.floatingLabels
        let beforePlatters = state.glassPlatters

        // Observe Combine emissions to ensure ZERO intermediate clearing (`count == 0`) or spurious fanout.
        var shapeEmissions: [[UUID]] = []
        var labelEmissionCount = 0
        var platterEmissionCount = 0
        var cancellables = Set<AnyCancellable>()
        state.$drawnShapes.dropFirst().sink { shapes in
            shapeEmissions.append(shapes.map(\.id))
        }.store(in: &cancellables)
        state.$floatingLabels.dropFirst().sink { _ in
            labelEmissionCount += 1
        }.store(in: &cancellables)
        state.$glassPlatters.dropFirst().sink { _ in
            platterEmissionCount += 1
        }.store(in: &cancellables)

        // Turn 17 emits ONLY one new circle (exact Issue #75 reproduction).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 525,285,100 blue width 6 id turn17_circle", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.drawnShapes.count, 5)
        for (sid, expected) in beforeSnapshots {
            let live = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == sid }))
            XCTAssertEqual(live.id, expected.id, "Existing shape '\(sid)' must keep its exact UUID across syncs")
            XCTAssertEqual(live.animationDelay, expected.animationDelay, "Existing shape '\(sid)' must not reset animationDelay")
            XCTAssertEqual(live.createdAt, expected.createdAt, "Existing shape '\(sid)' must preserve createdAt")
        }

        let newCircle = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "turn17_circle" }))
        XCTAssertFalse(Set(beforeSnapshots.values.map(\.id)).contains(newCircle.id), "New shape must allocate a fresh UUID")

        // Verify zero intermediate clear emissions and zero mutations to untouched labels/platters.
        XCTAssertFalse(shapeEmissions.contains(where: \.isEmpty), "drawnShapes must never momentarily clear to empty during sync")
        XCTAssertEqual(labelEmissionCount, 0, "Untouched floatingLabels must not emit objectWillChange on shape append")
        XCTAssertEqual(platterEmissionCount, 0, "Untouched glassPlatters must not emit objectWillChange on shape append")
        XCTAssertEqual(state.floatingLabels, beforeLabels)
        XCTAssertEqual(state.glassPlatters, beforePlatters)

        // Redundant re-sync with zero canonical changes must emit zero Combine updates.
        let emissionsBeforeNoOp = shapeEmissions.count
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncInkLayerToAppState()
        XCTAssertEqual(shapeEmissions.count, emissionsBeforeNoOp, "No-op sync must not re-publish drawnShapes")
        XCTAssertEqual(labelEmissionCount, 0)
        XCTAssertEqual(platterEmissionCount, 0)
    }

    @MainActor
    func testUpdatingSameShapeIDMutatesInPlaceWithoutChangingUUIDOrAffectingUnrelatedPrimitives() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,240,200 red width 3 id hero_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 640,360,80 cyan width 4 id untouched_circle", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen yellow 6 300,300 380,340", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let initialHero = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "hero_box" }))
        let initialCircle = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "untouched_circle" }))
        let initialPen = try XCTUnwrap(state.drawnShapes.first(where: { $0.kind == .pen }))

        // Update hero_box geometry & color using the same semantic ID.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 140,150,360,290 green width 8 id hero_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let updatedHero = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "hero_box" }))
        XCTAssertEqual(updatedHero.id, initialHero.id, "In-place update of same shapeID must preserve its UUID")
        XCTAssertEqual(updatedHero.createdAt, initialHero.createdAt)
        XCTAssertEqual(updatedHero.animationDelay, 0.0)
        XCTAssertEqual(updatedHero.color.name, "green")
        XCTAssertEqual(updatedHero.lineWidth, 8.0)
        XCTAssertEqual(updatedHero.rect?.minX ?? -1, 140.0 * 2.0, accuracy: 0.5)

        // Unrelated primitives must remain completely untouched.
        let afterCircle = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "untouched_circle" }))
        let afterPen = try XCTUnwrap(state.drawnShapes.first(where: { $0.kind == .pen }))
        XCTAssertEqual(afterCircle, initialCircle)
        XCTAssertEqual(afterPen, initialPen)

        // Precisely remove hero_box from canonical storage -> only hero_box disappears.
        XCTAssertTrue(session.drawingOverlay.removeDrawing(id: "hero_box"))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertNil(state.drawnShapes.first(where: { $0.shapeID == "hero_box" }))
        XCTAssertEqual(state.drawnShapes.first(where: { $0.shapeID == "untouched_circle" }), initialCircle)
        XCTAssertEqual(state.drawnShapes.first(where: { $0.kind == .pen }), initialPen)
    }

    @MainActor
    func testHighStrokeCountMultiCanvasDrawingRetainsOver128ShapesAndCapsWithoutOscillation() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        XCTAssertGreaterThanOrEqual(AppState.maxDrawnShapes, 512)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas open id sketch title Sketch 400,60,1180,660", pictureBounds: pictureBounds)
        )
        session.syncCanvasWindowsToAppState()

        // Draw 80 desktop strokes + 80 canvas strokes = 160 strokes (> legacy 128 global cap).
        for i in 0..<80 {
            let y = 80 + (i % 60) * 8
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine("ink pen cyan 4 60,\(y) 260,\(y + 10)", pictureBounds: pictureBounds)
            )
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine("ink pen pink 4 460,\(y) 660,\(y + 10)", pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.drawnShapes.count, 160, "Complex 160-stroke desktop+canvas drawing must not drop early strokes")
        XCTAssertEqual(state.visibleDesktopShapes.count, 80)
        XCTAssertEqual(state.shapes(forCanvas: "sketch").count, 80)

        let existingIDs = state.drawnShapes.map(\.id)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 160,160,40 yellow id final_badge", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.drawnShapes.count, 161)
        XCTAssertEqual(state.drawnShapes.first?.shapeID, "final_badge")
        XCTAssertEqual(Array(state.drawnShapes.suffix(160).map(\.id)), existingIDs)

        // Verify cap > maxDrawnShapes is stable and oscillation-free on repeated reconciles.
        let overflowCount = AppState.maxDrawnShapes + 12
        let synthetic: [DrawnShape] = (0..<overflowCount).map { idx in
            DrawnShape(
                kind: .line,
                color: .defaultCyan,
                startPoint: CGPoint(x: Double(idx), y: 10),
                endPoint: CGPoint(x: Double(idx) + 20, y: 30),
                shapeID: "cap_\(idx)"
            )
        }
        state.reconcileShapes(synthetic)
        XCTAssertEqual(state.drawnShapes.count, AppState.maxDrawnShapes)
        XCTAssertEqual(state.drawnShapes.first?.shapeID, "cap_12")
        XCTAssertEqual(state.drawnShapes.last?.shapeID, "cap_\(overflowCount - 1)")

        let cappedUUIDs = state.drawnShapes.map(\.id)
        var publishCount = 0
        let token = state.$drawnShapes.dropFirst().sink { _ in publishCount += 1 }
        defer { token.cancel() }

        state.reconcileShapes(synthetic)
        XCTAssertEqual(state.drawnShapes.map(\.id), cappedUUIDs, "Repeated reconcile at cap must not oscillate or evict surviving shapes")
        XCTAssertEqual(publishCount, 0)
    }

    @MainActor
    func testMultiDisplayRoundTripSeparatesSharedShapeIDsAndKeepsSameDisplayIdentityStable() async throws {
        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202
        let screen1 = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screen2 = CGRect(x: 1440, y: 0, width: 2560, height: 1440)

        let (state, session, cleanup) = try makeSession(displayID: display1, screenRect: screen1)
        defer { cleanup() }

        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screen1, imageWidth: 1440, imageHeight: 900)
        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: screen2, imageWidth: 1280, imageHeight: 720)
        let d1Bounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        let d2Bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        // Display 1
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1440, height: 900)
        session.inkLayer.pictureSize = CGSize(width: 1440, height: 900)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,300,220 red id shared_box", pictureBounds: d1Bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 5 200,400 320,440", pictureBounds: d1Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        let d1Box = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "shared_box" }))
        XCTAssertEqual(d1Box.displayID, display1)

        // Switch Display 1 -> Display 2 (different display with same shapeID "shared_box")
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.canvasWindows.setActiveDisplay(display2)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame2.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 50,50,200,150 blue id shared_box", pictureBounds: d2Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        let d2Box = try XCTUnwrap(state.shapes(forDisplay: display2).first(where: { $0.shapeID == "shared_box" }))
        XCTAssertEqual(d2Box.displayID, display2)
        XCTAssertNotEqual(d2Box.id, d1Box.id, "Distinct displays sharing a shapeID must not reuse the other display's UUID")
        XCTAssertEqual(state.shapes(forDisplay: display2).count, 1)
        XCTAssertEqual(state.shapes(forDisplay: display1).count, 2, "Issue #95: Display 1 shapes must remain projected while Display 2 is active")

        // Switch back Display 2 -> Display 1
        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.canvasWindows.setActiveDisplay(display1)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1440, height: 900)
        session.inkLayer.pictureSize = CGSize(width: 1440, height: 900)
        session.syncDrawingOverlayToAppStateForTesting()

        let d1BoxRestored = try XCTUnwrap(state.shapes(forDisplay: display1).first(where: { $0.shapeID == "shared_box" }))
        let d1PenRestored = try XCTUnwrap(state.shapes(forDisplay: display1).first(where: { $0.kind == .pen }))
        XCTAssertEqual(d1BoxRestored.displayID, display1)
        XCTAssertEqual(d1PenRestored.displayID, display1)
        XCTAssertEqual(d1BoxRestored.id, d1Box.id, "Display 1 shape UUID must survive unbroken across multi-display switch")

        // Appending on Display 1 preserves restored Display 1 UUIDs.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 500,300,40 green id d1_extra", pictureBounds: d1Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.shapes(forDisplay: display1).first(where: { $0.shapeID == "shared_box" })?.id, d1BoxRestored.id)
        XCTAssertEqual(state.shapes(forDisplay: display1).first(where: { $0.kind == .pen })?.id, d1PenRestored.id)
    }

    // MARK: - 2. 1-Point & Zero-Length `ink pen` Dot Projection and Rendering

    @MainActor
    func testSinglePointAndZeroLengthInkPenProjectToDesktopAndCanvasAsSolidDot() async throws {
        // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // 1. Exact Issue #75 reproduction: `ink pen down yellow 22 350,275` followed immediately by `ink pen up`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen down yellow 22 350,275", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen up", pictureBounds: pictureBounds)
        )
        session.syncInkLayerToAppState()

        XCTAssertEqual(session.inkLayer.strokes.count, 1)
        XCTAssertEqual(session.inkLayer.strokes[0].points, [CGPoint(x: 350, y: 275)])

        let desktopDot = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.kind == .pen }))
        XCTAssertEqual(desktopDot.color.name, "yellow")
        XCTAssertEqual(desktopDot.lineWidth, 22.0, accuracy: 0.01)
        XCTAssertEqual(desktopDot.points?.count, 1)
        XCTAssertEqual(desktopDot.points?[0].x ?? -1, 350.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(desktopDot.points?[0].y ?? -1, 275.0 * 2.0, accuracy: 0.5)
        // Bounds must represent a 22x22 circle centered at (700, 550), not a 2x2 degenerate corner rect.
        XCTAssertEqual(desktopDot.screenBounds.midX, 700.0, accuracy: 0.5)
        XCTAssertEqual(desktopDot.screenBounds.midY, 550.0, accuracy: 0.5)
        XCTAssertEqual(desktopDot.screenBounds.width, 22.0, accuracy: 0.5)
        XCTAssertEqual(desktopDot.screenBounds.height, 22.0, accuracy: 0.5)

        // Pure renderer classification for 1-point dot.
        let dotGeometry = InkPathBuilder.resolvePenGeometry(
            points: desktopDot.points ?? [],
            lineWidth: desktopDot.lineWidth
        )
        XCTAssertEqual(dotGeometry, .dot(center: CGPoint(x: 700, y: 550), diameter: 22.0))
        let dotPath = InkPathBuilder.dotPath(center: CGPoint(x: 700, y: 550), diameter: 22.0)
        XCTAssertEqual(dotPath.boundingRect.width, 22.0, accuracy: 0.1)
        XCTAssertEqual(dotPath.boundingRect.height, 22.0, accuracy: 0.1)
        XCTAssertEqual(dotPath.boundingRect.midX, 700.0, accuracy: 0.1)
        XCTAssertEqual(dotPath.boundingRect.midY, 550.0, accuracy: 0.1)

        // 2. Coincident start & end points (`ink pen down` + `ink pen up` at identical coordinates) also resolve to a dot.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen down red 16 410,300", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen up 410,300", pictureBounds: pictureBounds)
        )
        session.syncInkLayerToAppState()

        let coincidentDot = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.color.name == "red" && $0.kind == .pen }))
        XCTAssertEqual(
            InkPathBuilder.resolvePenGeometry(points: coincidentDot.points ?? [], lineWidth: coincidentDot.lineWidth),
            .dot(center: CGPoint(x: 820, y: 600), diameter: 16.0)
        )
        XCTAssertEqual(coincidentDot.screenBounds.width, 16.0, accuracy: 0.5)
        XCTAssertEqual(coincidentDot.screenBounds.height, 16.0, accuracy: 0.5)

        // 3. Closed multi-point loop (first == last, non-zero intermediate vertices) must remain `.path`, NOT `.dot`.
        let closedLoop = [
            CGPoint(x: 100, y: 100),
            CGPoint(x: 180, y: 120),
            CGPoint(x: 150, y: 200),
            CGPoint(x: 100, y: 100)
        ]
        XCTAssertEqual(
            InkPathBuilder.resolvePenGeometry(points: closedLoop, lineWidth: 10.0),
            .path(points: closedLoop)
        )
        XCTAssertEqual(InkPathBuilder.resolvePenGeometry(points: [], lineWidth: 10.0), .empty)

        // 4. 1-point `ink pen` dot inside a floating canvas projects onto that canvas as well.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas open id flower title Flower 300,80,900,600", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen down yellow 24 600,320", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen up", pictureBounds: pictureBounds)
        )
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()

        let canvasDot = try XCTUnwrap(state.shapes(forCanvas: "flower").first(where: { $0.kind == .pen }))
        XCTAssertEqual(canvasDot.canvasID, "flower")
        XCTAssertEqual(canvasDot.lineWidth, 24.0, accuracy: 0.01)
        XCTAssertEqual(
            InkPathBuilder.resolvePenGeometry(points: canvasDot.points ?? [], lineWidth: canvasDot.lineWidth),
            .dot(center: CGPoint(x: 1200, y: 640), diameter: 24.0)
        )
    }

    // MARK: - 3. Desktop `ink text1` & Floating Label Clamping Inside `visibleFrame` (Anti-Dock Clipping)

    func testLocalVisibleRectConvertsAppKitVisibleFrameWithBottomLeftRightDockAndMenuBar() {
        // Bottom Dock (78pt) + top menu bar (38pt) on 1512x982 primary display.
        let panel = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let bottomDockVisible = CGRect(x: 0, y: 78, width: 1512, height: 866)
        let localBottom = CanvasGeometryModel.localVisibleRect(panelFrame: panel, visibleFrame: bottomDockVisible)
        XCTAssertEqual(localBottom, CGRect(x: 0, y: 38, width: 1512, height: 866))

        // Left Dock (72pt) + top menu bar (38pt).
        let leftDockVisible = CGRect(x: 72, y: 0, width: 1440, height: 944)
        let localLeft = CanvasGeometryModel.localVisibleRect(panelFrame: panel, visibleFrame: leftDockVisible)
        XCTAssertEqual(localLeft, CGRect(x: 72, y: 38, width: 1440, height: 944))

        // Right Dock (72pt) + top menu bar (38pt).
        let rightDockVisible = CGRect(x: 0, y: 0, width: 1440, height: 944)
        let localRight = CanvasGeometryModel.localVisibleRect(panelFrame: panel, visibleFrame: rightDockVisible)
        XCTAssertEqual(localRight, CGRect(x: 0, y: 38, width: 1440, height: 944))

        // Secondary display with non-zero negative AppKit origin.
        let secondaryPanel = CGRect(x: 1512, y: -100, width: 1920, height: 1080)
        let secondaryVisible = CGRect(x: 1512, y: -20, width: 1920, height: 975) // 25pt menu bar, 80pt bottom Dock
        let localSecondary = CanvasGeometryModel.localVisibleRect(panelFrame: secondaryPanel, visibleFrame: secondaryVisible)
        XCTAssertEqual(localSecondary, CGRect(x: 0, y: 25, width: 1920, height: 975))
    }

    func testDesktopInkText1AndFloatingLabelsStayAboveBottomDockAndInsideVisibleFrame() {
        let panelFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 38pt menu bar at top, 78pt Dock at bottom -> top of Dock in local top-left coords is y = 904.
        let visibleFrame = CGRect(x: 0, y: 78, width: 1512, height: 866)
        let visibleLocal = CanvasGeometryModel.localVisibleRect(panelFrame: panelFrame, visibleFrame: visibleFrame)
        let dockTopY = visibleLocal.maxY // 904pt

        // 1. Single-line `ink text1` anchored near bottom (exact Issue #75 scenario: y ≈ 0.93 -> rawY = 913pt inside Dock).
        let bottomPill = FloatingLabel(
            id: "ink_text_bottom01",
            text: "Done! The flower has 6 petals and a yellow center.",
            x: 0.25,
            y: 0.93,
            color: "white",
            fontSize: 24,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let pillAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: bottomPill,
            canvasSize: panelFrame.size,
            visibleLocalRect: visibleLocal
        )
        let pillMaxW = FloatingLabelBadgeView.resolvedMaxTextWidth(
            for: bottomPill,
            clampedX: pillAnchor.x,
            probeY: pillAnchor.y,
            safeRect: visibleLocal,
            clampToDesktopInsets: true,
            platterLocalRects: []
        )
        let pillSize = FloatingLabelBadgeView.estimatedBadgeSize(for: bottomPill, maxTextWidth: pillMaxW)
        XCTAssertLessThanOrEqual(
            pillAnchor.y + pillSize.height,
            dockTopY,
            "Single-line bottom ink text1 pill must stay strictly above the macOS Dock"
        )
        XCTAssertGreaterThanOrEqual(pillAnchor.y, visibleLocal.minY)

        // 2. Multi-line `ink text1` anchored at bottom must lift higher to keep ALL lines above the Dock.
        let multiLinePill = FloatingLabel(
            id: "ink_text_multi01",
            text: "Line 1 summary\nLine 2 detail\nLine 3 final takeaway",
            x: 0.25,
            y: 0.95,
            color: "white",
            fontSize: 24,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let multiAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: multiLinePill,
            canvasSize: panelFrame.size,
            visibleLocalRect: visibleLocal
        )
        let multiMaxW = FloatingLabelBadgeView.resolvedMaxTextWidth(
            for: multiLinePill,
            clampedX: multiAnchor.x,
            probeY: multiAnchor.y,
            safeRect: visibleLocal,
            clampToDesktopInsets: true,
            platterLocalRects: []
        )
        let multiSize = FloatingLabelBadgeView.estimatedBadgeSize(for: multiLinePill, maxTextWidth: multiMaxW)
        XCTAssertLessThan(multiAnchor.y, pillAnchor.y, "Taller 3-line pill must clamp higher than 1-line pill")
        XCTAssertLessThanOrEqual(
            multiAnchor.y + multiSize.height,
            dockTopY,
            "All lines of a multi-line ink text1 pill must stay strictly above the macOS Dock"
        )

        // 3. Centered floating label (`anchorTopLeft == false`) near bottom must also stay above Dock.
        let centeredBottom = FloatingLabel(
            id: "centered_bottom",
            text: "Bottom Notice",
            x: 0.5,
            y: 0.96,
            color: "white",
            fontSize: 22,
            backing: .glass,
            anchorTopLeft: false
        )
        let centeredAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: centeredBottom,
            canvasSize: panelFrame.size,
            visibleLocalRect: visibleLocal
        )
        let centeredMaxW = FloatingLabelBadgeView.resolvedMaxTextWidth(
            for: centeredBottom,
            clampedX: centeredAnchor.x,
            probeY: centeredAnchor.y,
            safeRect: visibleLocal,
            clampToDesktopInsets: true,
            platterLocalRects: []
        )
        let centeredSize = FloatingLabelBadgeView.estimatedBadgeSize(for: centeredBottom, maxTextWidth: centeredMaxW)
        XCTAssertLessThanOrEqual(
            centeredAnchor.y + centeredSize.height * 0.5,
            dockTopY,
            "Centered bottom label must not extend under the macOS Dock"
        )

        // 4. Top label near y = 0.02 must stay below the 38pt macOS menu bar.
        let topLabel = FloatingLabel(
            id: "ink_text_top01",
            text: "Top Status",
            x: 0.3,
            y: 0.02,
            color: "white",
            fontSize: 20,
            backing: .dark,
            anchorTopLeft: true
        )
        let topAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: topLabel,
            canvasSize: panelFrame.size,
            visibleLocalRect: visibleLocal
        )
        XCTAssertGreaterThanOrEqual(topAnchor.y, visibleLocal.minY + 12.0, "Top label must clear the macOS menu bar")

        // 5. Left and Right Dock clamping keeps horizontal bounds clear of vertical Docks.
        let leftDockLocal = CanvasGeometryModel.localVisibleRect(
            panelFrame: panelFrame,
            visibleFrame: CGRect(x: 72, y: 0, width: 1440, height: 944)
        )
        let leftEdgeLabel = FloatingLabel(
            id: "ink_text_left01",
            text: "Left edge",
            x: 0.02,
            y: 0.5,
            fontSize: 20,
            backing: .dark,
            anchorTopLeft: true
        )
        let leftAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: leftEdgeLabel,
            canvasSize: panelFrame.size,
            visibleLocalRect: leftDockLocal
        )
        XCTAssertGreaterThanOrEqual(leftAnchor.x, leftDockLocal.minX + 12.0, "Label must clear a left-mounted Dock")

        let rightDockLocal = CanvasGeometryModel.localVisibleRect(
            panelFrame: panelFrame,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 944)
        )
        let rightEdgeLabel = FloatingLabel(
            id: "ink_text_right01",
            text: "Right edge",
            x: 0.98,
            y: 0.5,
            fontSize: 20,
            backing: .dark,
            anchorTopLeft: true
        )
        let rightAnchor = FloatingLabelBadgeView.clampedAnchor(
            for: rightEdgeLabel,
            canvasSize: panelFrame.size,
            visibleLocalRect: rightDockLocal
        )
        let rightMaxW = FloatingLabelBadgeView.resolvedMaxTextWidth(
            for: rightEdgeLabel,
            clampedX: rightAnchor.x,
            probeY: rightAnchor.y,
            safeRect: rightDockLocal,
            clampToDesktopInsets: true,
            platterLocalRects: []
        )
        let rightSize = FloatingLabelBadgeView.estimatedBadgeSize(for: rightEdgeLabel, maxTextWidth: rightMaxW)
        XCTAssertLessThanOrEqual(
            rightAnchor.x + rightSize.width,
            rightDockLocal.maxX,
            "Label must clear a right-mounted Dock"
        )

        // 6. InkCloseHitTester hover bounds align with the Dock-safe visibleBounds.
        let displayCG = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visibleCG = CGRect(x: 0, y: 38, width: 1512, height: 866)
        let hitBounds = InkCloseHitTester.estimatedLabelBounds(
            for: bottomPill,
            displayBounds: displayCG,
            visibleBounds: visibleCG
        )
        XCTAssertTrue(
            visibleCG.contains(hitBounds),
            "InkCloseHitTester estimated bounds (\(hitBounds)) must remain inside Dock-safe visibleBounds (\(visibleCG))"
        )
    }

    // MARK: - 4. Round-1 Adversarial Regression Tests (P1-1..P1-4 & P2-1)

    @MainActor
    func testOverlappingSameIDUpdatePreservesUUIDAndMatchesCanonicalZOrderAndHitTest() async throws {
        let screenRect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let (state, session, cleanup) = try makeSession(displayID: 751, screenRect: screenRect)
        defer { cleanup() }

        // Draw overlapping A, then B, then update A with the same ID.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 200,200,420,380 red width 4 id shape_a", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 220,220,440,400 blue width 4 id shape_b", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: 751).map(\.id), ["shape_a", "shape_b"])
        XCTAssertEqual(state.drawnShapes.map(\.shapeID), ["shape_a", "shape_b"])
        let uuidA = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "shape_a" })?.id)
        let uuidB = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "shape_b" })?.id)

        // Updating shape_a moves it to the top of canonical z-order (`[shape_b, shape_a]`).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 200,200,420,380 green width 6 id shape_a", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: 751).map(\.id), ["shape_b", "shape_a"])
        XCTAssertEqual(
            state.drawnShapes.map(\.shapeID),
            ["shape_b", "shape_a"],
            "AppState.drawnShapes z-order must match canonical DesktopDrawingOverlay order after same-ID update"
        )
        XCTAssertEqual(state.drawnShapes[0].id, uuidB, "shape_b must retain its UUID")
        XCTAssertEqual(state.drawnShapes[1].id, uuidA, "Updated shape_a must reuse its UUID while moving topmost")
        XCTAssertEqual(state.drawnShapes[1].color.name, "green")

        // Under Issue #88 unified spatial clustering, two overlapping ungrouped desktop boxes merge
        // into one spatial cluster containing both UUIDs (with topmost updated `shape_a` last).
        let overlapCG = CGPoint(x: 300.0 * 2.0, y: 300.0 * 2.0)
        let unifiedHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: overlapCG,
                shapes: state.visibleDesktopShapes,
                labels: [],
                displayBounds: screenRect
            )
        )
        guard case .inkCluster(_, let unifiedIDs, _, _) = unifiedHit else {
            return XCTFail("Expected unified .inkCluster for overlapping ungrouped desktop boxes")
        }
        XCTAssertEqual(unifiedIDs, [uuidB, uuidA])

        // When shapes belong to distinct explicit groups, reverse z-order hit-testing at the overlap
        // point still selects topmost updated `shape_a`.
        var explicitlyGrouped = state.visibleDesktopShapes
        for idx in explicitlyGrouped.indices {
            explicitlyGrouped[idx].group = explicitlyGrouped[idx].shapeID == "shape_a" ? "grp_a" : "grp_b"
        }
        let groupedHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: overlapCG,
                shapes: explicitlyGrouped,
                labels: [],
                displayBounds: screenRect
            )
        )
        guard case .shapeGroup(let key, let ids, _) = groupedHit else {
            return XCTFail("Expected .shapeGroup hit at overlap for distinct explicit groups")
        }
        XCTAssertEqual(key, "group:grp_a", "Topmost updated shape_a must win reverse z-order hit testing")
        XCTAssertEqual(ids, [uuidA])
    }

    @MainActor
    func testMixedVectorAndInkAtCapacityCapRemainsStrictlyIdempotentAndConfluentAcross10Syncs() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // Seed 1 vector shape + 511 ink strokes = 512 (exact maxDrawnShapes capacity).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 40,40,120,120 red width 3 id vec_anchor", pictureBounds: pictureBounds)
        )
        for i in 0..<(AppState.maxDrawnShapes - 1) {
            let y = 60 + (i % 50) * 10
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine("ink pen cyan 3 160,\(y) 240,\(y + 4)", pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.drawnShapes.count, AppState.maxDrawnShapes)

        // Add the 512th ink stroke -> total canonical = 513 (> 512 cap), synced via ink-only path.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen yellow 4 300,300 420,340", pictureBounds: pictureBounds)
        )
        session.syncInkLayerToAppState()
        XCTAssertEqual(state.drawnShapes.count, AppState.maxDrawnShapes)

        let baselineShapeIDs = state.drawnShapes.map(\.shapeID)
        let baselineUUIDs = state.drawnShapes.map(\.id)

        var shapePublishCount = 0
        let shapeToken = state.$drawnShapes.dropFirst().sink { _ in shapePublishCount += 1 }
        defer { shapeToken.cancel() }

        // 10 consecutive scoped ink-only syncs AND 10 full syncs (interleaved) must be strictly idempotent
        // and confluent: identical items, order, UUIDs, and 0 extra Combine publications.
        for _ in 0..<10 {
            session.syncInkLayerToAppState()
            XCTAssertEqual(state.drawnShapes.map(\.shapeID), baselineShapeIDs)
            XCTAssertEqual(state.drawnShapes.map(\.id), baselineUUIDs)

            session.syncDrawingOverlayToAppStateForTesting()
            XCTAssertEqual(state.drawnShapes.map(\.shapeID), baselineShapeIDs)
            XCTAssertEqual(state.drawnShapes.map(\.id), baselineUUIDs)
        }
        XCTAssertEqual(shapePublishCount, 0, "Repeated scoped/full syncs at 512 cap must emit zero Combine updates")

        // Verify the same strict idempotency & confluence for FloatingLabel capacity cap (48).
        let baseDrawingLabel = FloatingLabel(id: "vec_lbl", text: "V", x: 0.1, y: 0.1, source: .drawing)
        let overflowInkLabels = (0..<AppState.maxFloatingLabels).map { i in
            FloatingLabel(id: "ink_text_cap\(i)", text: "I\(i)", x: 0.2, y: 0.2, source: .ink)
        }
        state.reconcileFloatingLabels([baseDrawingLabel] + overflowInkLabels)
        XCTAssertEqual(state.floatingLabels.count, AppState.maxFloatingLabels)
        let baselineLabelKeys = state.floatingLabels.map(\.semanticKey)

        var labelPublishCount = 0
        let labelToken = state.$floatingLabels.dropFirst().sink { _ in labelPublishCount += 1 }
        defer { labelToken.cancel() }

        for _ in 0..<10 {
            state.reconcileFloatingLabels([baseDrawingLabel] + overflowInkLabels)
            XCTAssertEqual(state.floatingLabels.map(\.semanticKey), baselineLabelKeys)
        }
        XCTAssertEqual(labelPublishCount, 0, "Repeated label reconciles at 48 cap must emit zero Combine updates")
    }

    @MainActor
    func testVectorLabelWithInkTextPrefixIDSurvivesInkOnlySyncAndDismissesCleanly() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // Legitimate vector label whose user-chosen ID starts with "ink_text_".
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 100,100 white id ink_text_note : Vector Label A", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let vectorLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "ink_text_note" }))
        XCTAssertEqual(vectorLabel.source, .drawing)
        XCTAssertFalse(DesktopSession.isInkTextLabel(vectorLabel))

        // Subsequent ink-only commands + syncInkLayerToAppState must NEVER delete `ink_text_note`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 4 200,200 320,260", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 22 400,200:Real Ink Reply", pictureBounds: pictureBounds)
        )
        session.syncInkLayerToAppState()

        let survivingVector = try XCTUnwrap(
            state.floatingLabels.first(where: { $0.id == "ink_text_note" }),
            "Drawing label with 'ink_text_' prefix ID must survive ink-only sync"
        )
        XCTAssertEqual(survivingVector.text, "Vector Label A")
        XCTAssertEqual(survivingVector.source, .drawing)
        let realInk = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Real Ink Reply" }))
        XCTAssertEqual(realInk.source, .ink)
        XCTAssertTrue(DesktopSession.isInkTextLabel(realInk))

        // Dismissing `ink_text_note` via AppState callback must fall through to drawingOverlay and remove it permanently.
        state.onFloatingLabelDismissed?("ink_text_note")
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertNil(state.floatingLabels.first(where: { $0.id == "ink_text_note" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: 751).contains(where: { $0.id == "ink_text_note" }))
        XCTAssertNotNil(state.floatingLabels.first(where: { $0.text == "Real Ink Reply" }))
    }

    func testPlatterAndDockClampingConvergesInsideSafeRectAndMatchesHoverHitBox() {
        let displayCG = CGRect(x: 0, y: 0, width: 1512, height: 982)

        // Scenario A: Narrow platter sitting above bottom Dock (`y: 500..880`, `x: 300..560`).
        // A long label starts in the bottom Dock (`y: 0.93` -> `rawY = 913pt`, outside platter).
        // Lifting it above Dock moves it into the narrow platter, forcing multi-line wrapping;
        // unified `resolveLayout` must re-clamp for the taller wrapped height so all lines stay above Dock
        // AND `InkCloseHitTester` must compute the exact same bounding box.
        let bottomVisibleCG = CGRect(x: 0, y: 38, width: 1512, height: 866) // Dock top = 904
        let narrowPlatter = CGRect(x: 300, y: 500, width: 260, height: 380)
        let longBottomLabel = FloatingLabel(
            id: "ink_text_platter_dock",
            text: "This long explanation wraps onto several lines once lifted into the narrow glass platter above the Dock.",
            x: 320.0 / 1512.0,
            y: 0.93,
            color: "white",
            fontSize: 22,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true,
            source: .ink
        )
        let layoutA = FloatingLabelBadgeView.resolveLayout(
            for: longBottomLabel,
            canvasSize: displayCG.size,
            visibleLocalRect: bottomVisibleCG,
            clampToDesktopInsets: true,
            topInset: 0,
            platterLocalRects: [narrowPlatter]
        )
        let hitBoundsA = InkCloseHitTester.estimatedLabelBounds(
            for: longBottomLabel,
            displayBounds: displayCG,
            visibleBounds: bottomVisibleCG,
            platterLocalRects: [narrowPlatter]
        )
        XCTAssertTrue(
            bottomVisibleCG.contains(layoutA.estimatedRect),
            "Wrapped label lifted into narrow platter (\(layoutA.estimatedRect)) must remain strictly inside safeRect (\(bottomVisibleCG))"
        )
        XCTAssertLessThanOrEqual(
            layoutA.estimatedRect.maxX,
            narrowPlatter.maxX,
            "Label lifted into narrow platter must wrap inside platter width"
        )
        XCTAssertEqual(
            hitBoundsA,
            layoutA.estimatedRect,
            "InkCloseHitTester bounds must match FloatingLabelBadgeView.resolveLayout 1:1 when platters are present"
        )

        // Also test the adversarial shallow narrow platter (`y: 780..880`) where lifting could cross its top edge (2-cycle guard).
        let shallowPlatter = CGRect(x: 300, y: 780, width: 260, height: 100)
        let layoutShallow = FloatingLabelBadgeView.resolveLayout(
            for: longBottomLabel,
            canvasSize: displayCG.size,
            visibleLocalRect: bottomVisibleCG,
            clampToDesktopInsets: true,
            topInset: 0,
            platterLocalRects: [shallowPlatter]
        )
        XCTAssertTrue(
            bottomVisibleCG.contains(layoutShallow.estimatedRect),
            "Shallow platter 2-cycle case (\(layoutShallow.estimatedRect)) must still stay strictly inside safeRect (\(bottomVisibleCG))"
        )

        // Scenario B: Platter extending into a right-mounted Dock (`maxX = 1500` vs right Dock `safeRect.maxX = 1440`).
        let rightVisibleCG = CGRect(x: 0, y: 38, width: 1440, height: 944)
        let rightOverlapPlatter = CGRect(x: 1180, y: 200, width: 320, height: 220)
        let rightPlatterLabel = FloatingLabel(
            id: "ink_text_right_platter",
            text: "Wide platter content near right Dock must intersect safeRect width cleanly.",
            x: 1200.0 / 1512.0,
            y: 220.0 / 982.0,
            color: "white",
            fontSize: 22,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true,
            source: .ink
        )
        let layoutB = FloatingLabelBadgeView.resolveLayout(
            for: rightPlatterLabel,
            canvasSize: displayCG.size,
            visibleLocalRect: rightVisibleCG,
            clampToDesktopInsets: true,
            topInset: 0,
            platterLocalRects: [rightOverlapPlatter]
        )
        let hitBoundsB = InkCloseHitTester.estimatedLabelBounds(
            for: rightPlatterLabel,
            displayBounds: displayCG,
            visibleBounds: rightVisibleCG,
            platterLocalRects: [rightOverlapPlatter]
        )
        XCTAssertTrue(
            rightVisibleCG.contains(layoutB.estimatedRect),
            "Label inside platter overlapping right Dock (\(layoutB.estimatedRect)) must stay strictly inside rightVisibleCG (\(rightVisibleCG))"
        )
        XCTAssertEqual(hitBoundsB, layoutB.estimatedRect)
    }

    func testSinglePointAndSubPixelPenClassificationMatchesScreenBoundsAndMinimumDiameter() {
        // 1. Diagonal micro-segment `dx = 0.4, dy = 0.4` (`hypot = 0.5657 >= 0.5`):
        //    BOTH `InkPathBuilder.resolvePenGeometry` and `DrawnShape.screenBounds` must classify it as `.path` (NOT `.dot`).
        let diagPts = [CGPoint(x: 100.0, y: 100.0), CGPoint(x: 100.4, y: 100.4)]
        let diagGeom = InkPathBuilder.resolvePenGeometry(points: diagPts, lineWidth: 20.0)
        XCTAssertEqual(diagGeom, .path(points: diagPts))
        let diagShape = DrawnShape(kind: .pen, lineWidth: 20.0, points: diagPts)
        XCTAssertEqual(
            diagShape.screenBounds,
            CGRect(x: 100.0, y: 100.0, width: 2.0, height: 2.0),
            "When resolvePenGeometry returns .path, screenBounds must use path bounds rather than centered 20x20 dot bounds"
        )

        // 2. Sub-threshold micro-segment `dx = 0.3, dy = 0.3` (`hypot = 0.4243 < 0.5`):
        //    BOTH classify as `.dot` with diameter `lineWidth = 20.0`.
        let subPts = [CGPoint(x: 100.0, y: 100.0), CGPoint(x: 100.3, y: 100.3)]
        XCTAssertEqual(
            InkPathBuilder.resolvePenGeometry(points: subPts, lineWidth: 20.0),
            .dot(center: CGPoint(x: 100.0, y: 100.0), diameter: 20.0)
        )
        let subShape = DrawnShape(kind: .pen, lineWidth: 20.0, points: subPts)
        XCTAssertEqual(subShape.screenBounds, CGRect(x: 90.0, y: 90.0, width: 20.0, height: 20.0))

        // 3. Minimum dot diameter lower bound (`lineWidth = 1.0`) is unified (`2.0`) across geometry, dotPath, and screenBounds.
        let thinPts = [CGPoint(x: 50.0, y: 60.0)]
        XCTAssertEqual(
            InkPathBuilder.resolvePenGeometry(points: thinPts, lineWidth: 1.0),
            .dot(center: CGPoint(x: 50.0, y: 60.0), diameter: InkPathBuilder.minDotDiameter)
        )
        let thinShape = DrawnShape(kind: .pen, lineWidth: 1.0, points: thinPts)
        XCTAssertEqual(
            thinShape.screenBounds,
            InkPathBuilder.dotPath(center: CGPoint(x: 50.0, y: 60.0), diameter: 1.0).boundingRect
        )
    }

    // MARK: - 5. Round-2 Adversarial Regression Tests (Cross-Source Same-ID & Post-Cap Deletion Confluence)

    @MainActor
    func testSameIDCrossSourceDrawingAndInkLabelsCoexistWithoutOverwritingEachOther() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // 1. Direct AppState reconciliation: identical ID across `.drawing` and `.ink` sources must coexist.
        let drawingSame = FloatingLabel(
            id: "ink_text_deadbeef",
            text: "Drawing Label",
            x: 0.15,
            y: 0.20,
            source: .drawing
        )
        let inkSame = FloatingLabel(
            id: "ink_text_deadbeef",
            text: "Ink Reply",
            x: 0.55,
            y: 0.60,
            backing: .dark,
            backgroundColor: "black",
            source: .ink
        )
        state.reconcileFloatingLabels([drawingSame, inkSame])
        XCTAssertEqual(state.floatingLabels.count, 2, "Same-ID .drawing and .ink labels must not overwrite each other")
        XCTAssertEqual(state.floatingLabels.map(\.semanticKey), [drawingSame.semanticKey, inkSame.semanticKey])

        // Updating only the `.ink` entry preserves `.drawing` untouched.
        var inkUpdated = inkSame
        inkUpdated.text = "Ink Reply Updated"
        state.reconcileFloatingLabels([drawingSame, inkUpdated])
        XCTAssertEqual(state.floatingLabels.count, 2)
        XCTAssertEqual(state.floatingLabels.first(where: { $0.source == .drawing })?.text, "Drawing Label")
        XCTAssertEqual(state.floatingLabels.first(where: { $0.source == .ink })?.text, "Ink Reply Updated")

        // Removing only `.ink` leaves `.drawing` intact.
        state.reconcileFloatingLabels([drawingSame])
        XCTAssertEqual(state.floatingLabels, [drawingSame])

        // 2. End-to-end DesktopSession projection: create a real `ink text1`, grab its exact sync ID,
        //    and create a vector `label` with that exact same ID -> both must coexist across both sync paths.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 400,300:Real Ink Entry", pictureBounds: pictureBounds)
        )
        session.syncInkLayerToAppState()
        let projectedInk = try XCTUnwrap(state.floatingLabels.first(where: { $0.source == .ink }))
        let collidingID = projectedInk.id

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 100,100 white id \(collidingID) : Colliding Drawing Label", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.floatingLabels.filter { $0.id == collidingID }.count, 2)
        XCTAssertNotNil(state.floatingLabels.first(where: { $0.id == collidingID && $0.source == .drawing }))
        XCTAssertNotNil(state.floatingLabels.first(where: { $0.id == collidingID && $0.source == .ink }))

        session.syncInkLayerToAppState()
        XCTAssertEqual(state.floatingLabels.filter { $0.id == collidingID }.count, 2)
    }

    @MainActor
    func testDeletingOneInkPrimitiveAtCapacityCapConfluentlyRestoresEvictedVectorPrimitiveOnBothInkAndFullSync() async throws {
        let (state, session, cleanup) = try makeSession()
        defer { cleanup() }

        // Part A: Shapes (512 cap) — 1 vector box + 512 ink strokes = 513 canonical, then remove 1 ink stroke.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 40,40,120,120 red width 3 id cap_vec_box", pictureBounds: pictureBounds)
        )
        for i in 0..<AppState.maxDrawnShapes {
            let y = 60 + (i % 50) * 10
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine("ink pen cyan 3 160,\(y) 240,\(y + 4)", pictureBounds: pictureBounds)
            )
        }
        session.syncInkLayerToAppState()
        XCTAssertEqual(state.drawnShapes.count, AppState.maxDrawnShapes)
        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == "cap_vec_box" }))

        // Delete 1 ink stroke (leaving 1 vector + 511 ink = 512 canonical) and run ONLY `syncInkLayerToAppState()`.
        let strokeToDelete = try XCTUnwrap(session.inkLayer.strokes.last)
        let strokeSyncID = "ink_\(strokeToDelete.id.uuidString.prefix(8).lowercased())"
        XCTAssertTrue(session.inkLayer.removeStroke(matchingSyncID: strokeSyncID))
        session.syncInkLayerToAppState()

        XCTAssertEqual(state.drawnShapes.count, AppState.maxDrawnShapes)
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.shapeID == "cap_vec_box" }),
            "Deleting 1 ink stroke at 512 cap must restore the evicted vector shape on ink sync"
        )
        let afterInkDeleteIDs = state.drawnShapes.map(\.shapeID)
        let afterInkDeleteUUIDs = state.drawnShapes.map(\.id)

        var shapePublishCount = 0
        let shapeToken = state.$drawnShapes.dropFirst().sink { _ in shapePublishCount += 1 }
        defer { shapeToken.cancel() }

        // Subsequent full sync must match ink sync 100% with 0 Combine emissions and 0 UUID churn.
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.drawnShapes.map(\.shapeID), afterInkDeleteIDs)
        XCTAssertEqual(state.drawnShapes.map(\.id), afterInkDeleteUUIDs)
        XCTAssertEqual(shapePublishCount, 0, "Full sync after ink deletion at cap must be strictly confluent (0 diffs)")

        // Part B: Labels (48 cap) — 1 vector label + 48 non-overlapping ink text1 entries = 49 canonical, then remove 1 ink text1.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 20,20 white id cap_vec_lbl : Anchor", pictureBounds: pictureBounds)
        )
        for i in 0..<AppState.maxFloatingLabels {
            let col = i % 6
            let row = i / 6
            let x = 40 + col * 200
            let y = 50 + row * 80
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine("ink text1 white 12 \(x),\(y):t\(i)", pictureBounds: pictureBounds)
            )
        }
        XCTAssertEqual(session.inkLayer.texts.count, AppState.maxFloatingLabels)
        session.syncInkLayerToAppState()
        XCTAssertEqual(state.floatingLabels.count, AppState.maxFloatingLabels)
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "cap_vec_lbl" && $0.source == .drawing }))

        let textToDelete = try XCTUnwrap(session.inkLayer.texts.last)
        let textSyncID = "ink_text_\(textToDelete.id.uuidString.prefix(8).lowercased())"
        XCTAssertTrue(session.inkLayer.removeText(matchingSyncID: textSyncID))
        session.syncInkLayerToAppState()

        XCTAssertEqual(state.floatingLabels.count, AppState.maxFloatingLabels)
        XCTAssertTrue(
            state.floatingLabels.contains(where: { $0.id == "cap_vec_lbl" && $0.source == .drawing }),
            "Deleting 1 ink text1 at 48 cap must restore the evicted vector label on ink sync"
        )
        let afterLabelDeleteKeys = state.floatingLabels.map(\.semanticKey)

        var labelPublishCount = 0
        let labelToken = state.$floatingLabels.dropFirst().sink { _ in labelPublishCount += 1 }
        defer { labelToken.cancel() }

        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.floatingLabels.map(\.semanticKey), afterLabelDeleteKeys)
        XCTAssertEqual(labelPublishCount, 0, "Full sync after ink label deletion at cap must be strictly confluent (0 diffs)")
    }
}
