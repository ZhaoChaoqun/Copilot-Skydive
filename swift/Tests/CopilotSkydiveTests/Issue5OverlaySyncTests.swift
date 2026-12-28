import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue5OverlaySyncTests: XCTestCase {

    // MARK: - Helpers

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        fillRed: CGFloat = 0.2,
        frameGeneration: UInt64 = 0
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
        ctx.setFillColor(red: fillRed, green: 0.3, blue: 0.4, alpha: 1.0)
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
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: frameGeneration
        )
    }

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.issue5.overlay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    // MARK: - P1 #1: DesktopCanvasPanel subscribes to state.$activeCapturedDisplayID

    @MainActor
    func testActiveDisplayResolverPrefersCapturedDisplayIDAndFallsBack() {
        let primary = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 904),
            displayID: 101
        )
        let secondary = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055),
            displayID: 202
        )
        let screens = [primary, secondary]

        XCTAssertEqual(ActiveDisplayResolver.screenIndex(forDisplayID: 202, screens: screens), 1)
        XCTAssertEqual(ActiveDisplayResolver.screenIndex(forDisplayID: 101, screens: screens), 0)
        XCTAssertNil(ActiveDisplayResolver.screenIndex(forDisplayID: 0, screens: screens))
        XCTAssertNil(ActiveDisplayResolver.screenIndex(forDisplayID: 999, screens: screens))

        // Mouse sits on primary display (101), but captured display is secondary (202) -> resolves secondary.
        XCTAssertEqual(
            ActiveDisplayResolver.resolvedScreenIndex(
                preferredDisplayID: 202,
                mouseLocation: CGPoint(x: 400, y: 400),
                screens: screens,
                mainScreenIndex: 0
            ),
            1
        )

        // When preferredDisplayID is 0 or disconnected, falls back to mouse location screen.
        XCTAssertEqual(
            ActiveDisplayResolver.resolvedScreenIndex(
                preferredDisplayID: 0,
                mouseLocation: CGPoint(x: 400, y: 400),
                screens: screens,
                mainScreenIndex: 1
            ),
            0
        )
        XCTAssertEqual(
            ActiveDisplayResolver.resolvedScreenIndex(
                preferredDisplayID: 999,
                mouseLocation: CGPoint(x: 2000, y: 500),
                screens: screens,
                mainScreenIndex: 0
            ),
            1
        )

        // Live NSScreen lookup returns matching screen for real main display and nil for 0/unknown.
        if let firstScreen = NSScreen.screens.first,
           let id = ActiveDisplayResolver.displayID(for: firstScreen) {
            XCTAssertTrue(ActiveDisplayResolver.screen(forDisplayID: id) === firstScreen)
        }
        XCTAssertNil(ActiveDisplayResolver.screen(forDisplayID: 0))
        XCTAssertNil(ActiveDisplayResolver.screen(forDisplayID: CGDirectDisplayID.max))
    }

    @MainActor
    func testDesktopCanvasPanelRelocatesOverlayWhenActiveCapturedDisplayIDChanges() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let primaryFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let secondaryFrame = CGRect(x: 1512, y: 0, width: 1920, height: 1080)

        let controller = DesktopCanvasPanelController(state: state)
        controller.screenFrameOverrideForTesting = { displayID in
            if displayID == 202 {
                return (frame: secondaryFrame, visibleFrame: secondaryFrame)
            }
            return (frame: primaryFrame, visibleFrame: primaryFrame)
        }

        // Switching activeCapturedDisplayID to secondary display moves overlay geometry and panel frame.
        state.activeCapturedDisplayID = 202
        let movedToSecondary = await waitUntil {
            await MainActor.run {
                controller.currentPanelFrameForTesting == secondaryFrame
                    && controller.inkOverlayFrameForTesting == secondaryFrame
            }
        }
        XCTAssertTrue(movedToSecondary, "DesktopCanvasPanel must relocate to secondary display when activeCapturedDisplayID changes")

        // Switching back to primary display relocates geometry and panel frame back.
        state.activeCapturedDisplayID = 101
        let movedBackToPrimary = await waitUntil {
            await MainActor.run {
                controller.currentPanelFrameForTesting == primaryFrame
                    && controller.inkOverlayFrameForTesting == primaryFrame
            }
        }
        XCTAssertTrue(movedBackToPrimary, "DesktopCanvasPanel must relocate back to primary display when activeCapturedDisplayID changes")
    }

    // MARK: - P1 #4: Dismissed or dragged platters sync back to drawingOverlay & inkLayer

    func testDesktopDrawingOverlayUpdatePlatterRectAndLabelOrigin() throws {
        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1280, height: 800))
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        _ = try overlay.apply(
            command: try DesktopCommandSyntax.parseCommandLine(
                "platter 200,150,600,350 tint black radius 16 id card1",
                pictureBounds: bounds
            )
        )
        _ = try overlay.apply(
            command: try DesktopCommandSyntax.parseCommandLine(
                "label 220,180 white style body id lbl1 : Hello",
                pictureBounds: bounds
            )
        )

        let movedRect = CGRect(x: 450, y: 260, width: 400, height: 200)
        XCTAssertTrue(overlay.updatePlatterRect(id: "CARD1", rect: movedRect))
        XCTAssertFalse(overlay.updatePlatterRect(id: "lbl1", rect: movedRect))
        XCTAssertFalse(overlay.updatePlatterRect(id: "card1", rect: CGRect(x: 0, y: 0, width: 0, height: 100)))

        let movedOrigin = CGPoint(x: 470, y: 290)
        XCTAssertTrue(overlay.updateLabelOrigin(id: "LBL1", origin: movedOrigin))
        XCTAssertFalse(overlay.updateLabelOrigin(id: "card1", origin: movedOrigin))

        let drawings = overlay.allDrawings(for: .desktop)
        XCTAssertEqual(drawings.first(where: { $0.id == "card1" })?.rect, movedRect)
        XCTAssertEqual(drawings.first(where: { $0.id == "lbl1" })?.rect?.origin, movedOrigin)
    }

    @MainActor
    func testPlatterDragAndDismissPersistAcrossSubsequentDrawingSyncs() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let frame = try makeDisplayFrame(
            displayID: CGMainDisplayID(),
            screenRect: screenRect,
            imageWidth: 1280,
            imageHeight: 800
        )
        let env = DesktopEnvironment(captureFrame: { _ in frame })
        let session = DesktopSession(state: state, environment: env)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 800)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)

        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)
        // Draw platter, enclosed label, enclosed ink text1, and an outside label.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "platter 200,160,640,380 tint black radius 18 id reply_bg",
                pictureBounds: bounds
            )
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "label 240,200 white style body id reply_lbl : Inside Platter",
                pictureBounds: bounds
            )
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "ink text1 white 24 240,280 id ink_inside:Ink Inside",
                pictureBounds: bounds
            )
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "label 900,600 cyan style body id outside_lbl : Outside",
                pictureBounds: bounds
            )
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let initialPlatter = try XCTUnwrap(state.glassPlatters.first(where: { $0.id == "reply_bg" }))
        let initialInsideLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "reply_lbl" }))
        let initialInkLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Ink Inside" }))
        let initialOutsideLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "outside_lbl" }))

        // 1. Drag platter by (+240, +160) screen points.
        let draggedOrigin = CGPoint(
            x: initialPlatter.screenRect.origin.x + 240,
            y: initialPlatter.screenRect.origin.y + 160
        )
        state.moveGlassPlatter(id: "reply_bg", toScreenOrigin: draggedOrigin, desktopBounds: screenRect)

        let expectedInsideX = initialInsideLabel.x + 240.0 / Double(screenRect.width)
        let expectedInsideY = initialInsideLabel.y + 160.0 / Double(screenRect.height)
        let expectedInkX = initialInkLabel.x + 240.0 / Double(screenRect.width)
        let expectedInkY = initialInkLabel.y + 160.0 / Double(screenRect.height)

        // Trigger a subsequent draw command + sync and confirm NO snap-back occurs.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 40,40,120,100 red id extra_box", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let persistedPlatter = try XCTUnwrap(state.glassPlatters.first(where: { $0.id == "reply_bg" }))
        XCTAssertEqual(persistedPlatter.screenRect.origin.x, draggedOrigin.x, accuracy: 1.0)
        XCTAssertEqual(persistedPlatter.screenRect.origin.y, draggedOrigin.y, accuracy: 1.0)

        let persistedInsideLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "reply_lbl" }))
        XCTAssertEqual(persistedInsideLabel.x, expectedInsideX, accuracy: 0.002)
        XCTAssertEqual(persistedInsideLabel.y, expectedInsideY, accuracy: 0.002)

        let persistedInkLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Ink Inside" }))
        XCTAssertEqual(persistedInkLabel.x, expectedInkX, accuracy: 0.002)
        XCTAssertEqual(persistedInkLabel.y, expectedInkY, accuracy: 0.002)

        let persistedOutsideLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "outside_lbl" }))
        XCTAssertEqual(persistedOutsideLabel.x, initialOutsideLabel.x, accuracy: 0.001)
        XCTAssertEqual(persistedOutsideLabel.y, initialOutsideLabel.y, accuracy: 0.001)

        // 2. Dismiss platter via `×` and trigger another draw command + sync -> confirm NO resurrection occurs.
        XCTAssertTrue(state.removeGlassPlatter(id: "reply_bg", desktopBounds: screenRect))
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 100,100,30 blue id extra_circle", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.glassPlatters.contains(where: { $0.id == "reply_bg" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "reply_lbl" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.text == "Ink Inside" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "outside_lbl" }))
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .desktop).contains(where: { $0.id == "extra_circle" }))
        XCTAssertFalse(session.drawingOverlay.allDrawings(for: .desktop).contains(where: { $0.id == "reply_bg" }))
        XCTAssertFalse(session.drawingOverlay.allDrawings(for: .desktop).contains(where: { $0.id == "reply_lbl" }))
        XCTAssertTrue(session.inkLayer.texts.isEmpty)
    }
}
