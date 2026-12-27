import XCTest
@testable import CopilotSkydive

final class InkGestureCancellationTests: XCTestCase {
    func testCancellationSealsOnlyReceivedPointsOnceAcrossDisplays() throws {
        let layer = InkLayer()
        layer.setActiveDisplay(1)
        _ = try layer.execute(.init(tool: .pen, gesture: .down, points: [.init(x: 20, y: 30)]), targetCanvasID: "board")
        _ = try layer.execute(.init(tool: .pen, gesture: .move, points: [.init(x: 40, y: 50)]))
        let strokeID = try XCTUnwrap(layer.activeStrokeID)
        layer.setActiveDisplay(2)
        _ = try layer.execute(.init(tool: .selection, gesture: .down, points: [.init(x: 90, y: 90)]))
        layer.setActiveDisplay(3)

        XCTAssertTrue(layer.cancelActiveTools())
        XCTAssertFalse(layer.cancelActiveTools())
        XCTAssertNil(layer.state(forDisplay: 2).selectionStartPoint)
        XCTAssertNil(layer.state(forDisplay: 2).activeTool)
        layer.setActiveDisplay(1)
        XCTAssertNil(layer.activeTool)
        XCTAssertNil(layer.activeStrokeID)
        XCTAssertNil(layer.cursor.activeTool)
        XCTAssertThrowsError(try layer.execute(.init(tool: .pen, gesture: .up, points: [.init(x: 500, y: 500)])))
        XCTAssertEqual(layer.strokes.map(\.id), [strokeID])
        XCTAssertEqual(layer.strokes.first?.targetCanvasID, "board")
        XCTAssertEqual(layer.strokes.first?.points, [CGPoint(x: 20, y: 30), CGPoint(x: 40, y: 50)])
    }

    func testOpenCanvasStrokeMovesAndSealsOnlyOnDestinationDisplay() throws {
        let layer = InkLayer()
        layer.setActiveDisplay(1)
        _ = try layer.execute(.init(tool: .pen, gesture: .down, points: [.init(x: 120, y: 130)]), targetCanvasID: "board")
        _ = try layer.execute(.init(tool: .pen, gesture: .move, points: [.init(x: 140, y: 150)]))
        let id = try XCTUnwrap(layer.activeStrokeID)
        layer.migrateCanvasInk(
            canvasID: "board", fromFrame: CGRect(x: 100, y: 100, width: 100, height: 100),
            toFrame: CGRect(x: 300, y: 200, width: 200, height: 100), toDisplayID: 2
        )
        XCTAssertNil(layer.activeStrokeID)
        XCTAssertNil(layer.activeTool)
        XCTAssertNil(layer.cursor.activeTool)
        let dest = layer.state(forDisplay: 2)
        XCTAssertEqual(dest.activeStrokeID, id)
        XCTAssertEqual(dest.activeTool, .pen)
        XCTAssertEqual(dest.platterCursor, InkPlatterCursor(position: CGPoint(x: 380, y: 250), activeTool: .pen))
        XCTAssertTrue(dest.strokes.isEmpty)

        XCTAssertTrue(layer.cancelActiveTools())
        XCTAssertTrue(layer.strokes(forDisplay: 1).isEmpty)
        XCTAssertNil(layer.state(forDisplay: 2).activeTool)
        let sealed = layer.strokes(forDisplay: 2)
        XCTAssertEqual(sealed.map(\.id), [id])
        XCTAssertEqual(sealed.first?.targetCanvasID, "board")
        XCTAssertEqual(sealed.first?.points, [CGPoint(x: 340, y: 230), CGPoint(x: 380, y: 250)])
    }

    func testMigratingStrokeDoesNotOverwriteAnotherActiveTool() throws {
        let layer = InkLayer()
        layer.setActiveDisplay(1)
        _ = try layer.execute(.init(tool: .pen, gesture: .down, points: [.init(x: 20, y: 30), .init(x: 40, y: 50)]), targetCanvasID: "board")
        let moving = try XCTUnwrap(layer.activeStrokeID)
        layer.setActiveDisplay(2)
        _ = try layer.execute(.init(tool: .pen2, gesture: .down, points: [.init(x: 90, y: 80)]))
        let local = try XCTUnwrap(layer.activeStrokeID)
        layer.migrateCanvasInk(
            canvasID: "board", fromFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            toFrame: CGRect(x: 100, y: 100, width: 100, height: 100), toDisplayID: 2
        )
        XCTAssertEqual(layer.activeStrokeID, local)
        XCTAssertEqual(layer.activeTool, .pen2)
        XCTAssertEqual(layer.strokes.map(\.id), [moving])
        XCTAssertEqual(layer.strokes.first?.points.last, CGPoint(x: 140, y: 150))
        XCTAssertTrue(layer.strokes(forDisplay: 1).isEmpty)
    }

    func testCancellationClearsBackgroundPositionAndSelectionRect() throws {
        let layer = InkLayer()
        _ = try layer.execute(.init(tool: .bg, gesture: .move, points: [.init(x: 10, y: 10)]))
        _ = try layer.execute(.init(tool: .bg, gesture: .down))
        XCTAssertTrue(layer.cancelActiveTools())
        XCTAssertNil(layer.state(forDisplay: 0).bgPositionedPoint)
        XCTAssertThrowsError(try layer.execute(.init(tool: .bg, gesture: .down))) { error in
            XCTAssertEqual(error as? DesktopControlError, .positionBgBeforeDown)
        }
        _ = try layer.execute(.init(tool: .bg, gesture: .move, points: [.init(x: 20, y: 20)]))
        XCTAssertFalse(layer.cancelActiveTools(), "Positioning alone is not an interrupted stroke")
        XCTAssertNil(layer.state(forDisplay: 0).bgPositionedPoint)
        _ = try layer.execute(.init(tool: .selection, gesture: .down, points: [.init(x: 25, y: 25)]))
        _ = try layer.execute(.init(tool: .selection, gesture: .move, points: [.init(x: 90, y: 90)]))
        XCTAssertNotNil(layer.selection.selectionRect)
        XCTAssertTrue(layer.cancelActiveTools())
        XCTAssertNil(layer.selection.selectionRect)
        XCTAssertNil(layer.state(forDisplay: 0).selectionStartPoint)
    }

    func testMoveWithoutDownIsAStateErrorEvenWithValidPoints() {
        let layer = InkLayer()
        for tool: InkTool in [.pen, .selection] {
            XCTAssertThrowsError(try layer.execute(.init(tool: tool, gesture: .move, points: [.init(x: 25, y: 35)]))) { error in
                XCTAssertEqual(error as? DesktopControlError, .inactiveInkTool(requested: tool, active: nil))
                XCTAssertFalse(error.localizedDescription.contains("Supply at least one drawing point."))
            }
        }
    }

    func testMismatchedLiftDoesNotCloseAnotherTool() throws {
        let layer = InkLayer()
        _ = try layer.execute(.init(tool: .pen2, gesture: .down, points: [.init(x: 20, y: 30)]))
        for tool: InkTool in [.pen, .selection, .eraser, .bg] {
            XCTAssertThrowsError(try layer.execute(.init(tool: tool, gesture: .up))) { error in
                XCTAssertEqual(error as? DesktopControlError, .inactiveInkTool(requested: tool, active: .pen2))
            }
            XCTAssertEqual(layer.activeTool, .pen2)
            XCTAssertEqual(layer.cursor.activeTool, .pen2)
        }
        XCTAssertTrue(layer.cancelActiveTools())
        XCTAssertTrue(layer.strokes.isEmpty)
    }
}
