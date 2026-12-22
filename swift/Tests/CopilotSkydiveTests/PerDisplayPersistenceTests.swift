import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class PerDisplayPersistenceTests: XCTestCase {

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)

    // MARK: - 1. DesktopDrawingOverlay Per-Display Persistence

    func testDesktopDrawingOverlayPersistsAndIsolatesPerDisplay() throws {
        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1440, height: 900))
        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202

        XCTAssertEqual(overlay.currentActiveDisplayID(), 0)

        // Draw box & platter on Display 1
        overlay.setActiveDisplay(display1)
        XCTAssertEqual(overlay.currentActiveDisplayID(), display1)

        let boxCmd = try DesktopCommandSyntax.parseCommandLine(
            "box 100,100,400,300 red width 3 id hero_box",
            pictureBounds: pictureBounds
        )
        let platterCmd = try DesktopCommandSyntax.parseCommandLine(
            "platter 500,120,900,360 tint #111111cc radius 16 id info_platter",
            pictureBounds: pictureBounds
        )
        _ = try overlay.apply(command: boxCmd, target: .desktop)
        _ = try overlay.apply(command: platterCmd, target: .desktop)

        XCTAssertEqual(overlay.allDrawings(for: .desktop).map(\.id), ["hero_box", "info_platter"])
        XCTAssertEqual(overlay.drawings(forDisplay: display1).count, 2)
        XCTAssertTrue(overlay.drawings(forDisplay: display2).isEmpty)

        // Switch to Display 2: Display 2 starts empty while Display 1 persists
        overlay.setActiveDisplay(display2)
        XCTAssertEqual(overlay.currentActiveDisplayID(), display2)
        XCTAssertTrue(overlay.allDrawings(for: .desktop).isEmpty)
        XCTAssertEqual(overlay.drawings(forDisplay: display1).count, 2)

        // Draw circle on Display 2 (and verify same ID on another display does not conflict)
        let circleCmd = try DesktopCommandSyntax.parseCommandLine(
            "circle 700,450,80 blue width 4 id ring_2",
            pictureBounds: pictureBounds
        )
        let sameIDOnDisplay2 = try DesktopCommandSyntax.parseCommandLine(
            "box 40,40,180,140 green width 2 id hero_box",
            pictureBounds: pictureBounds
        )
        _ = try overlay.apply(command: circleCmd, target: .desktop)
        _ = try overlay.apply(command: sameIDOnDisplay2, target: .desktop)

        XCTAssertEqual(overlay.allDrawings(for: .desktop).map(\.id), ["ring_2", "hero_box"])
        XCTAssertEqual(overlay.drawings(forDisplay: display2).map(\.id), ["ring_2", "hero_box"])
        XCTAssertEqual(overlay.drawings(forDisplay: display1).map(\.id), ["hero_box", "info_platter"])
        XCTAssertEqual(overlay.allDisplayIDsWithDrawings(), [display1, display2])

        // Desktop-vs-canvas ID ambiguity is still enforced
        let canvasConflict = try DesktopCommandSyntax.parseCommandLine(
            "circle 200,200,40 yellow id ring_2",
            pictureBounds: pictureBounds
        )
        XCTAssertThrowsError(try overlay.apply(command: canvasConflict, target: .canvas("board_1"))) { err in
            XCTAssertEqual(err as? DesktopControlError, .ambiguousDrawingIDDesktopAndCanvas("ring_2"))
        }

        // Hit-test dismiss on Display 2 only removes from Display 2
        XCTAssertTrue(overlay.hitTestDismiss(at: CGPoint(x: 700, y: 450), target: .desktop))
        XCTAssertEqual(overlay.drawings(forDisplay: display2).map(\.id), ["hero_box"])
        XCTAssertEqual(overlay.drawings(forDisplay: display1).map(\.id), ["hero_box", "info_platter"])

        // Clearing Display 2 leaves Display 1 completely untouched
        overlay.clearDisplay(display2)
        XCTAssertTrue(overlay.drawings(forDisplay: display2).isEmpty)
        XCTAssertEqual(overlay.allDisplayIDsWithDrawings(), [display1])
        XCTAssertEqual(overlay.drawings(forDisplay: display1).map(\.id), ["hero_box", "info_platter"])

        // Switch back to Display 1 and verify original box & platter persisted
        overlay.setActiveDisplay(display1)
        let restored = overlay.allDrawings(for: .desktop)
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored[0].kind, .box)
        XCTAssertEqual(restored[0].id, "hero_box")
        XCTAssertEqual(restored[1].kind, .platter)
        XCTAssertEqual(restored[1].id, "info_platter")
    }

    func testDesktopDrawingOverlayLegacyDisplayZeroRemainsBackwardCompatible() throws {
        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1440, height: 900))
        let boxCmd = try DesktopCommandSyntax.parseCommandLine(
            "box 50,50,250,200 cyan id legacy_box",
            pictureBounds: pictureBounds
        )
        _ = try overlay.apply(command: boxCmd)
        XCTAssertEqual(overlay.allDrawings(for: .desktop).map(\.id), ["legacy_box"])
        XCTAssertTrue(overlay.allDisplayIDsWithDrawings().isEmpty)

        let clearCmd = try DesktopCommandSyntax.parseCommandLine("annotations.clear")
        _ = try overlay.apply(command: clearCmd)
        XCTAssertTrue(overlay.allDrawings(for: .desktop).isEmpty)
    }

    // MARK: - 2. InkLayer Per-Display Ink & Clipboard Persistence

    func testInkLayerPersistsPerDisplayAndIsolatesClipboard() throws {
        let ink = InkLayer(pictureSize: CGSize(width: 1440, height: 900))
        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202

        // Display 1: draw pen stroke, add text1, turn bg on, select & copy
        ink.setActiveDisplay(display1)
        XCTAssertEqual(ink.activeDisplayID, display1)

        _ = try ink.execute(InkCommand(
            tool: .pen,
            gesture: .stroke,
            color: "red",
            size: 5,
            points: [
                SkydiveAppEvent.Point(x: 100, y: 100),
                SkydiveAppEvent.Point(x: 220, y: 160),
            ]
        ))
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 300, y: 200)],
            text: "Display 1 Note"
        ))
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .on, color: "black"))

        // Select stroke on Display 1 and copy it into Display 1's ink clipboard
        _ = try ink.execute(InkCommand(
            tool: .selection,
            gesture: .down,
            points: [SkydiveAppEvent.Point(x: 80, y: 80)]
        ))
        _ = try ink.execute(InkCommand(
            tool: .selection,
            gesture: .move,
            points: [SkydiveAppEvent.Point(x: 260, y: 200)]
        ))
        _ = try ink.execute(InkCommand(
            tool: .selection,
            gesture: .up,
            points: [SkydiveAppEvent.Point(x: 260, y: 200)]
        ))
        _ = try ink.execute(InkCommand(tool: .selection, gesture: .copy))

        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(ink.texts.count, 1)
        XCTAssertEqual(ink.texts.first?.text, "Display 1 Note")
        XCTAssertTrue(ink.background.isOn)
        XCTAssertEqual(ink.background.color, "black")
        XCTAssertEqual(ink.selection.clipboardStrokes.count, 1)

        // Switch to Display 2: starts completely clean
        ink.setActiveDisplay(display2)
        XCTAssertEqual(ink.activeDisplayID, display2)
        XCTAssertTrue(ink.strokes.isEmpty)
        XCTAssertTrue(ink.texts.isEmpty)
        XCTAssertFalse(ink.background.isOn)
        XCTAssertTrue(ink.selection.clipboardStrokes.isEmpty)

        // Attempting `selection paste` on Display 2 must fail with per-display clipboard error
        XCTAssertThrowsError(try ink.execute(InkCommand(
            tool: .selection,
            gesture: .paste,
            points: [SkydiveAppEvent.Point(x: 400, y: 300)]
        ))) { error in
            XCTAssertEqual(
                error as? DesktopControlError,
                .invalidCommandArgument("Copy or cut ink on this display before pasting.")
            )
        }

        // Draw independently on Display 2
        _ = try ink.execute(InkCommand(
            tool: .pen2,
            gesture: .stroke,
            color: "blue",
            points: [
                SkydiveAppEvent.Point(x: 500, y: 300),
                SkydiveAppEvent.Point(x: 640, y: 380),
            ]
        ))
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            points: [SkydiveAppEvent.Point(x: 520, y: 420)],
            text: "Display 2 Note"
        ))

        XCTAssertEqual(ink.strokes(forDisplay: display2).count, 1)
        XCTAssertEqual(ink.texts(forDisplay: display2).first?.text, "Display 2 Note")
        XCTAssertEqual(ink.strokes(forDisplay: display1).count, 1)
        XCTAssertEqual(ink.texts(forDisplay: display1).first?.text, "Display 1 Note")
        XCTAssertTrue(ink.background(forDisplay: display1).isOn)
        XCTAssertFalse(ink.background(forDisplay: display2).isOn)

        // Clear Display 2 and verify Display 1 is untouched
        ink.clearDisplay(display2)
        XCTAssertTrue(ink.strokes(forDisplay: display2).isEmpty)
        XCTAssertTrue(ink.texts(forDisplay: display2).isEmpty)
        XCTAssertEqual(ink.strokes(forDisplay: display1).count, 1)

        // Switch back to Display 1: strokes, text1, bg, and clipboard all persisted
        ink.setActiveDisplay(display1)
        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(ink.texts.count, 1)
        XCTAssertEqual(ink.texts.first?.text, "Display 1 Note")
        XCTAssertTrue(ink.background.isOn)
        XCTAssertEqual(ink.background.color, "black")
        XCTAssertEqual(ink.selection.clipboardStrokes.count, 1)

        // Pasting on Display 1 succeeds using Display 1's persisted ink clipboard
        _ = try ink.execute(InkCommand(
            tool: .selection,
            gesture: .paste,
            points: [SkydiveAppEvent.Point(x: 600, y: 500)]
        ))
        XCTAssertEqual(ink.strokes.count, 2)
        XCTAssertTrue(ink.strokes(forDisplay: display2).isEmpty)
    }

    // MARK: - 3. AppState Multi-Display Preferences & Optional displayID Tagging

    @MainActor
    func testAppStateMultiDisplayPreferencesDefaultsAndPersistence() {
        let suiteName = "skydive.test.multidisplay.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Fresh state defaults
        let state1 = AppState(userDefaults: defaults)
        XCTAssertTrue(state1.followsDisplays)
        XCTAssertFalse(state1.singleDisplayMode)
        XCTAssertNil(state1.selectedDisplayID)
        XCTAssertFalse(state1.isPeekingDisplay)
        XCTAssertEqual(state1.activeCapturedDisplayID, 0)

        // Mutate preferences and verify persistence into UserDefaults
        state1.followsDisplays = false
        state1.singleDisplayMode = true
        state1.selectedDisplayID = 42
        state1.isPeekingDisplay = true
        state1.activeCapturedDisplayID = 42

        XCTAssertEqual(defaults.object(forKey: AppState.followsDisplaysDefaultsKey) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: AppState.singleDisplayDefaultsKey) as? Bool, true)
        XCTAssertEqual((defaults.object(forKey: AppState.selectedDisplayIDDefaultsKey) as? NSNumber)?.uint32Value, 42)

        // Reload into a fresh AppState instance
        let state2 = AppState(userDefaults: defaults)
        XCTAssertFalse(state2.followsDisplays)
        XCTAssertTrue(state2.singleDisplayMode)
        XCTAssertEqual(state2.selectedDisplayID, 42)
        XCTAssertFalse(state2.isPeekingDisplay)
        XCTAssertEqual(state2.activeCapturedDisplayID, 0)

        // Clearing selectedDisplayID removes the stored key
        state2.selectedDisplayID = nil
        XCTAssertNil(defaults.object(forKey: AppState.selectedDisplayIDDefaultsKey))
        let state3 = AppState(userDefaults: defaults)
        XCTAssertNil(state3.selectedDisplayID)
    }

    @MainActor
    func testOverlayModelsOptionalDisplayIDTaggingAndCodableSafety() throws {
        // Default displayID is nil and 0 normalizes to nil
        let untaggedShape = DrawnShape(kind: .circle, center: CGPoint(x: 200, y: 200), radius: 40)
        XCTAssertNil(untaggedShape.displayID)

        let zeroShape = DrawnShape(kind: .circle, center: CGPoint(x: 200, y: 200), radius: 40, displayID: 0)
        XCTAssertNil(zeroShape.displayID)

        let taggedShape = DrawnShape(
            kind: .rect,
            rect: CGRect(x: 100, y: 100, width: 200, height: 120),
            shapeID: "s1",
            displayID: 77
        )
        XCTAssertEqual(taggedShape.displayID, 77)
        XCTAssertEqual(taggedShape.withID(UUID()).displayID, 77)
        XCTAssertEqual(taggedShape.withAttachedAppPID(999).displayID, 77)
        XCTAssertEqual(taggedShape.withDisplayID(88).displayID, 88)

        let taggedLabel = FloatingLabel(id: "lbl1", text: "Monitor 2", x: 0.5, y: 0.5, displayID: 77)
        XCTAssertEqual(taggedLabel.displayID, 77)

        let taggedPlatter = GlassPlatter(
            id: "plt1",
            screenRect: CGRect(x: 50, y: 50, width: 300, height: 160),
            displayID: 77
        )
        XCTAssertEqual(taggedPlatter.displayID, 77)

        // Codable round-trip preserves displayID
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let decodedShape = try decoder.decode(DrawnShape.self, from: encoder.encode(taggedShape))
        XCTAssertEqual(decodedShape.displayID, 77)

        let decodedLabel = try decoder.decode(FloatingLabel.self, from: encoder.encode(taggedLabel))
        XCTAssertEqual(decodedLabel.displayID, 77)

        let decodedPlatter = try decoder.decode(GlassPlatter.self, from: encoder.encode(taggedPlatter))
        XCTAssertEqual(decodedPlatter.displayID, 77)

        // Legacy JSON missing `displayID` decodes safely as `nil`
        let untaggedLabelData = try encoder.encode(FloatingLabel(id: "legacy", text: "Hi", x: 0.4, y: 0.4))
        let legacyDecodedLabel = try decoder.decode(FloatingLabel.self, from: untaggedLabelData)
        XCTAssertNil(legacyDecodedLabel.displayID)

        // AppState per-display query helpers filter cleanly
        let suiteName = "skydive.test.overlaymodels.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appState = AppState(userDefaults: defaults)

        appState.addShape(taggedShape)
        appState.addShape(DrawnShape(kind: .circle, center: CGPoint(x: 400, y: 300), radius: 50, displayID: 88))
        _ = appState.upsertFloatingLabel(id: "l1", text: "On 77", x: 0.2, y: 0.2, displayID: 77)
        _ = appState.upsertFloatingLabel(id: "l2", text: "On 88", x: 0.8, y: 0.8, displayID: 88)
        _ = appState.upsertGlassPlatter(id: "p1", screenRect: CGRect(x: 10, y: 10, width: 200, height: 100), displayID: 77)
        _ = appState.upsertGlassPlatter(id: "p2", screenRect: CGRect(x: 20, y: 20, width: 200, height: 100), displayID: 88)

        XCTAssertEqual(appState.shapes(forDisplay: 77).count, 1)
        XCTAssertEqual(appState.shapes(forDisplay: 88).count, 1)
        XCTAssertEqual(appState.labels(forDisplay: 77).map(\.id), ["l1"])
        XCTAssertEqual(appState.labels(forDisplay: 88).map(\.id), ["l2"])
        XCTAssertEqual(appState.platters(forDisplay: 77).map(\.id), ["p1"])
        XCTAssertEqual(appState.platters(forDisplay: 88).map(\.id), ["p2"])
    }
}
