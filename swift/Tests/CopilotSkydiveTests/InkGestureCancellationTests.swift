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
