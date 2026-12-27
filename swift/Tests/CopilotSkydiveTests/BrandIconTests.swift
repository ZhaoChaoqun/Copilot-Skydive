import AppKit
import XCTest
@testable import CopilotSkydive

final class BrandIconTests: XCTestCase {
    @MainActor
    func testAppTileAndMenuBarMarkAreNotInterchangeable() throws {
        let assets = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("assets")
        func load(_ name: String) throws -> NSBitmapImageRep {
            let data = try Data(contentsOf: assets.appendingPathComponent(name))
            return try XCTUnwrap(NSBitmapImageRep(data: data))
        }
        let icon = try load("brand_icon.png")
        let mark = try load("brand_mark.png")
        XCTAssertEqual(icon.pixelsWide, 1024)
        XCTAssertEqual(icon.pixelsHigh, 1024)
        XCTAssertEqual(mark.pixelsWide, 512)
        XCTAssertEqual(mark.pixelsHigh, 512)
        // The full-color tile has a solid cursor; the template uses negative space instead.
        XCTAssertGreaterThan(try XCTUnwrap(icon.colorAt(x: 512, y: 512)).alphaComponent, 0.99)
        XCTAssertLessThan(try XCTUnwrap(mark.colorAt(x: 256, y: 256)).alphaComponent, 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(mark.colorAt(x: 256, y: 100)).alphaComponent, 0.99)
        XCTAssertLessThan(try XCTUnwrap(mark.colorAt(x: 0, y: 0)).alphaComponent, 0.01)

        let template = NSImage(size: mark.size)
        template.addRepresentation(mark)
        func render(_ phase: AgentPhase, _ pulse: CGFloat = 0) throws -> Data {
            let image = MenuBarController.makeMenuBarIcon(
                for: phase, isMuted: phase == .muted, pulsePhase: pulse, mark: template
            )
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            XCTAssertEqual(image.accessibilityDescription, "Copilot Skydive")
            return try XCTUnwrap(image.tiffRepresentation)
        }
        let idle = try render(.idle)
        XCTAssertEqual(try render(.composing), idle)
        XCTAssertNotEqual(try render(.muted), idle)
        XCTAssertNotEqual(try render(.listening, .pi / 2), try render(.listening, -.pi / 2))
    }
}
