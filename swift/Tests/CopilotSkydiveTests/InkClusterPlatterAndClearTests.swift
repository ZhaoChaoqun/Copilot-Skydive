import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor InkClearMockTransport: RealtimeTransport {
    private(set) var sentUserTexts: [String] = []
    private(set) var cancelCount: Int = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentUserTexts.append(text)
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentUserTexts.append(text)
    }

    func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
    func createResponse() async throws {}

    func cancelResponse() async {
        cancelCount += 1
    }
}

final class InkClusterPlatterAndClearTests: XCTestCase {

    // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
    private let screenRect2x = CGRect(x: 0, y: 0, width: 2560, height: 1440)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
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
        ctx.setFillColor(red: 0.16, green: 0.20, blue: 0.26, alpha: 1.0)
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
            thumbnail: [UInt8](repeating: 48, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    private func makeSession(
        displayID: CGDirectDisplayID = 301,
        screenRect: CGRect? = nil,
        transport: InkClearMockTransport = InkClearMockTransport()
    ) throws -> (
        state: AppState,
        session: DesktopSession,
        panel: DesktopCanvasPanelController,
        transport: InkClearMockTransport,
        cleanup: () -> Void
    ) {
        _ = NSApplication.shared
        let resolvedScreen = screenRect ?? screenRect2x
        let suiteName = "skydive.test.inkcluster.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        let frame = try makeDisplayFrame(displayID: displayID, screenRect: resolvedScreen)
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            micPermission: { true },
            audioStart: {},
            frontmostApp: { ("Browser", "com.example.browser", 5100) },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        session.canvasWindows.pictureSize = CGSize(width: 1280, height: 720)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        session.canvasWindows.setActiveDisplay(displayID)
        state.activeCapturedDisplayID = displayID
        let panel = DesktopCanvasPanelController(state: state)
        state.activeExternalAppPID = 5100
        return (state, session, panel, transport, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Cross-Turn Spatial InkCluster, Member-Stroke Hit-Test & VisibleFrame Clamping

    @MainActor
    func testCrossTurnSpatialInkClusterMergesFlowerSeparatesSunRejectsEmptyUnionCornersAndNeverResurrects() async throws {
        let display1: CGDirectDisplayID = 301
        let display2: CGDirectDisplayID = 302
        let screen1 = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let screen2 = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let visible1 = CGRect(x: 0, y: 38, width: 1280, height: 604) // top menu bar 38pt, bottom Dock 78pt
        let (state, session, panel, _, cleanup) = try makeSession(displayID: display1, screenRect: screen1)
        defer { cleanup() }

        // Turn 1 (12 flower strokes around x=750..890, y=200..440): center, 6 petals, stem, 2 leaves, 2 eyes.
        let flowerBatch1: [String] = [
            "ink pen yellow 6 805,245 835,245 835,275 805,275 805,245",
            "ink pen pink 5 805,210 820,198 835,210 820,240",
            "ink pen pink 5 840,225 868,228 872,250 840,255",
            "ink pen pink 5 840,268 866,282 855,304 832,280",
            "ink pen pink 5 805,280 820,310 835,280",
            "ink pen pink 5 772,268 796,282 802,255 774,250",
            "ink pen pink 5 775,224 802,240 800,218 780,212",
            "ink pen green 5 820,308 820,385 822,440",
            "ink pen green 4 820,360 785,342 775,356 816,374",
            "ink pen green 4 822,375 858,358 868,372 824,390",
            "ink pen black 3 812,254 814,254",
            "ink pen black 3 828,254 830,254",
        ]
        for line in flowerBatch1 {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        // Turn 2 (13 more flower strokes: smile, petal highlights, and nearby sparkles within <= 36pt).
        let flowerBatch2: [String] = [
            "ink pen black 3 810,264 820,270 830,264",
            "ink pen magenta 3 812,208 820,218 828,208",
            "ink pen magenta 3 848,236 860,242 848,248",
            "ink pen magenta 3 844,278 854,290 838,288",
            "ink pen magenta 3 814,290 820,302 826,290",
            "ink pen magenta 3 782,262 794,266 786,274",
            "ink pen magenta 3 784,226 796,232 788,238",
            "ink pen gold 3 754,205 762,213",
            "ink pen gold 3 762,205 754,213",
            "ink pen gold 3 880,206 888,214",
            "ink pen gold 3 888,206 880,214",
            "ink pen gold 3 878,318 886,326",
            "ink pen gold 3 886,318 878,326",
        ]
        for line in flowerBatch2 {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }

        // Separate distant sun drawing on the left (`x=160..280`, >450pt away from flower).
        let sunStrokes: [String] = [
            "ink pen orange 6 200,190 240,190 240,230 200,230 200,190",
            "ink pen yellow 4 220,162 220,182",
            "ink pen yellow 4 220,238 220,258",
            "ink pen yellow 4 166,210 190,210",
            "ink pen yellow 4 250,210 276,210",
            "ink pen yellow 4 176,174 194,192",
        ]
        for line in sunStrokes {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes.count, 31)
        let clusters = InkCloseHitTester.inkClusters(from: state.visibleDesktopShapes)
        XCTAssertEqual(clusters.count, 2, "25 flower strokes must merge into 1 cluster while distant sun stays a 2nd cluster")

        let flowerCluster = try XCTUnwrap(clusters.first(where: { $0.shapeIDs.count == 25 }))
        let sunCluster = try XCTUnwrap(clusters.first(where: { $0.shapeIDs.count == 6 }))
        XCTAssertEqual(flowerCluster.strokeBounds.count, 25)
        XCTAssertEqual(sunCluster.strokeBounds.count, 6)

        // Hovering a flower stroke returns the entire 25-stroke `.inkCluster` with tooltip `"擦除此手绘"`.
        let flowerHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 820, y: 340),
                shapes: state.visibleDesktopShapes,
                labels: [],
                platters: [],
                displayBounds: screen1,
                visibleBounds: visible1
            )
        )
        XCTAssertEqual(flowerHit.tooltip, "擦除此手绘")
        guard case .inkCluster(_, let flowerIDs, let flowerBounds, let memberStrokeBounds) = flowerHit else {
            return XCTFail("Expected .inkCluster target for hovered flower stroke")
        }
        XCTAssertEqual(flowerIDs.count, 25)
        XCTAssertEqual(memberStrokeBounds.count, 25)

        // Member-stroke hit-testing: empty corner inside an L-shaped cluster's union rect must NOT trigger hover.
        let lStem = DrawnShape(
            kind: .pen,
            color: .parse("cyan"),
            lineWidth: 4,
            points: [CGPoint(x: 400, y: 200), CGPoint(x: 400, y: 420)],
            shapeID: "ink_lshape01",
            displayID: display1
        )
        let lBase = DrawnShape(
            kind: .pen,
            color: .parse("cyan"),
            lineWidth: 4,
            points: [CGPoint(x: 405, y: 420), CGPoint(x: 620, y: 420)],
            shapeID: "ink_lshape02",
            displayID: display1
        )
        XCTAssertEqual(InkCloseHitTester.inkClusters(from: [lStem, lBase]).count, 1)
        let emptyUnionCornerMiss = InkCloseHitTester.hitTest(
            cursorCGPoint: CGPoint(x: 540, y: 260),
            shapes: [lStem, lBase],
            labels: [],
            displayBounds: screen1,
            visibleBounds: visible1
        )
        XCTAssertNil(emptyUnionCornerMiss, "Empty whitespace inside an L-shaped union rect must never trigger hover ×")
        let lStemHit = InkCloseHitTester.hitTest(
            cursorCGPoint: CGPoint(x: 402, y: 310),
            shapes: [lStem, lBase],
            labels: [],
            displayBounds: screen1,
            visibleBounds: visible1
        )
        XCTAssertNotNil(lStemHit, "Hovering an actual member stroke must hit the L-shaped cluster")

        // Close button center clamps cleanly inside visibleBounds with 22pt inset (clearing menu bar & Dock).
        let topRightCornerBounds = CGRect(x: 1200, y: 20, width: 70, height: 60)
        let clampedTopRight = InkCloseHitTester.closeButtonCenterCG(
            for: topRightCornerBounds,
            displayBounds: screen1,
            visibleBounds: visible1
        )
        XCTAssertEqual(clampedTopRight.x, visible1.maxX - InkCloseHitTester.visibleEdgeInset, accuracy: 0.5)
        XCTAssertEqual(clampedTopRight.y, visible1.minY + InkCloseHitTester.visibleEdgeInset, accuracy: 0.5)

        let bottomDockBounds = CGRect(x: 600, y: 690, width: 80, height: 24)
        let clampedBottom = InkCloseHitTester.closeButtonCenterCG(
            for: bottomDockBounds,
            displayBounds: screen1,
            visibleBounds: visible1
        )
        XCTAssertLessThanOrEqual(clampedBottom.y, visible1.maxY - InkCloseHitTester.visibleEdgeInset + 0.5)
        _ = flowerBounds

        // Dismiss the 25-stroke flower cluster -> all 25 strokes removed from UI + canonical inkLayer, sun intact.
        panel.dismissInkCloseTargetForTesting(flowerHit)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 6)
        XCTAssertEqual(state.drawnShapes.count, 6)

        // Multi-display round-trip Display 1 -> Display 2 -> Display 1: zero resurrection and Issue #95 preservation.
        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: screen2)
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame2.geometry))
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(state.shapes(forDisplay: display2).isEmpty)
        XCTAssertEqual(state.shapes(forDisplay: display1).count, 6)

        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screen1)
        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 6, "Dismissed 25-stroke flower must never resurrect")
        XCTAssertEqual(state.drawnShapes.count, 6, "All 6 sun strokes must survive flower dismissal")
    }

    // MARK: - 2. Atomic Platter + Contained Labels Dismissal, Hover Priority & Overlapping Platter Protection

    @MainActor
    func testAtomicPlatterDismissalRemovesContainedLabelsPrioritizesPlatterHoverAndProtectsOtherPlatters() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, panel, _, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        // Calendar platter card containing 4 label lines + 2nd separate platter + standalone `ink text1` pill outside platters.
        let commands = [
            "platter 720,100,1180,320 tint black radius 16 id cal_card",
            "label 740,120 white style headline id cal_title : Today's Schedule",
            "label 740,160 white style body id cal_1 : 10:00 Standup",
            "label 740,200 white style body id cal_2 : 14:00 Architecture Review",
            "label 740,240 white style body id cal_3 : 16:30 Skydive QA",
            "platter 100,100,420,240 tint black radius 16 id notes_card",
            "label 120,130 white style body id notes_1 : Keep this note",
            "ink text1 white 20 120,460:Standalone Pill",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.glassPlatters.count, 2)
        XCTAssertEqual(state.floatingLabels.count, 6)

        // Hovering directly over any of the 4 labels inside `cal_card` offers the whole `.platter("cal_card")` target.
        for labelID in ["cal_title", "cal_1", "cal_2", "cal_3"] {
            let lbl = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == labelID }))
            let cursorCG = CGPoint(
                x: screenRect2x.minX + CGFloat(lbl.x) * screenRect2x.width + 20,
                y: screenRect2x.minY + CGFloat(lbl.y) * screenRect2x.height + 8
            )
            let hit = try XCTUnwrap(
                InkCloseHitTester.hitTest(
                    cursorCGPoint: cursorCG,
                    shapes: state.visibleDesktopShapes,
                    labels: state.visibleDesktopLabels,
                    platters: state.visibleDesktopPlatters,
                    displayBounds: screenRect2x
                )
            )
            guard case .platter(let hitPlatterID, _) = hit else {
                return XCTFail("Hovering label '\(labelID)' inside platter must resolve to .platter, got \(hit)")
            }
            XCTAssertEqual(hitPlatterID, "cal_card")
        }

        // Hovering the standalone `ink text1` pill outside platters still returns `.label`.
        let standalone = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Standalone Pill" }))
        let standaloneCursor = CGPoint(
            x: screenRect2x.minX + CGFloat(standalone.x) * screenRect2x.width + 16,
            y: screenRect2x.minY + CGFloat(standalone.y) * screenRect2x.height + 10
        )
        let standaloneHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: standaloneCursor,
                shapes: state.visibleDesktopShapes,
                labels: state.visibleDesktopLabels,
                platters: state.visibleDesktopPlatters,
                displayBounds: screenRect2x
            )
        )
        guard case .label(let hitLabelID, _) = standaloneHit else {
            return XCTFail("Standalone label outside platters must keep its own .label close target")
        }
        XCTAssertEqual(hitLabelID, standalone.id)
        XCTAssertEqual(standaloneHit.tooltip, "关闭此标签")

        // Dismiss `cal_card` atomically via InkCloseHoverController path -> removes platter + all 4 labels from UI & canonical.
        let calPlatter = try XCTUnwrap(state.glassPlatters.first(where: { $0.id == "cal_card" }))
        panel.dismissInkCloseTargetForTesting(.platter(id: "cal_card", bounds: calPlatter.screenRect))
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.glassPlatters.contains(where: { $0.id == "cal_card" }))
        for removedID in ["cal_title", "cal_1", "cal_2", "cal_3"] {
            XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == removedID }), "UI label \(removedID) must be atomically removed")
            XCTAssertFalse(
                session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == removedID }),
                "Canonical label \(removedID) must be atomically removed"
            )
        }
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "notes_card" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "notes_1" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Standalone Pill" }))

        // Overlapping platters: dismissing `overlap_a` must NOT delete a label enclosed by surviving `overlap_b`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 500,400,760,560 id overlap_a", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 660,400,920,560 id overlap_b", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 520,430 white id only_in_a : Only A", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 690,430 white id shared_in_b : Belongs to B", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.removeGlassPlatter(id: "overlap_a", desktopBounds: screenRect2x))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "only_in_a" }))
        XCTAssertTrue(
            state.floatingLabels.contains(where: { $0.id == "shared_in_b" }),
            "Label overlapping a different surviving platter must not be deleted when dismissing overlap_a"
        )
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "shared_in_b" }))

        XCTAssertTrue(state.removeGlassPlatter(id: "overlap_b", desktopBounds: screenRect2x))
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "shared_in_b" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "shared_in_b" }))
    }

    // MARK: - 3. Composer Right-Click + MenuBar Clear-All + Canvas Preservation + Tool Reset + One-Shot Notice

    @MainActor
    func testComposerRightClickAndMenuBarClearAllClearsCanonicalPreservesCanvasesResetsToolsAndEmitsOneShotNotice() async throws {
        let display1: CGDirectDisplayID = 301
        let display2: CGDirectDisplayID = 302
        let (state, session, _, transport, cleanup) = try makeSession(displayID: display1, screenRect: screenRect2x)
        defer { cleanup() }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }

        // Open standalone floating Canvas window with its own shape, label, ink stroke, and ink text1.
        let setupCommands = [
            #"canvas open id board title "Scratchpad" 40,40,360,260"#,
            "box 60,60,180,140 cyan id canvas_box canvas board",
            "label 70,150 white id canvas_lbl canvas board : Canvas Label",
            "ink pen yellow 4 80,80 140,120",
            "ink text1 white 16 90,190:Canvas Pill",
            // Desktop annotations on Display 1.
            "box 500,120,660,240 red id desk_box",
            "platter 720,120,1040,260 id desk_platter",
            "label 740,150 white id desk_lbl : Desktop Label",
            "ink pen magenta 5 520,300 660,360",
            "ink text1 white 18 520,420:Desktop Pill",
            // Start an active unclosed desktop pen gesture to verify active ink tool state resets cleanly.
            "ink pen down green 4 580,500",
        ]
        for line in setupCommands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        state.addHighlight(screenRect: CGRect(x: 400, y: 300, width: 120, height: 80), caption: "Spotlight")

        // Also place a desktop shape on Display 2 so multi-display clear is verified.
        session.drawingOverlay.setActiveDisplay(display2)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,260,200 blue id d2_box", pictureBounds: pictureBounds)
        )
        session.drawingOverlay.setActiveDisplay(display1)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.hasDesktopAnnotations)
        XCTAssertEqual(session.inkLayer.activeTool, .pen)
        XCTAssertNotNil(session.inkLayer.activeStrokeID)

        // 1. Trigger MenuBar `"清空全部桌面标注"` via real NSMenu action.
        let statusMenu = try XCTUnwrap(menuBar.statusMenuForTesting)
        let clearMenuIdx = try XCTUnwrap(statusMenu.items.firstIndex(where: { $0.title == "清空全部桌面标注" }))
        statusMenu.performActionForItem(at: clearMenuIdx)

        // Verify ALL desktop annotations cleared across UI & canonical storage (both displays), zero ghost resurrection.
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(state.hasDesktopAnnotations)
        XCTAssertTrue(state.visibleDesktopShapes.isEmpty)
        XCTAssertTrue(state.visibleDesktopLabels.isEmpty)
        XCTAssertTrue(state.visibleDesktopPlatters.isEmpty)
        XCTAssertTrue(state.highlights.isEmpty)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).isEmpty)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display2).isEmpty)

        // Standalone floating Canvas window AND all of its canvas-scoped items stay 100% intact.
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["board"])
        XCTAssertEqual(state.shapes(forCanvas: "board").count, 2) // canvas_box + canvas ink pen stroke
        XCTAssertEqual(state.labels(forCanvas: "board").count, 2) // canvas_lbl + Canvas Pill
        XCTAssertEqual(session.drawingOverlay.allDrawings(for: .canvas("board")).count, 2)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1)
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).map(\.text), ["Canvas Pill"])

        // Active desktop ink tool state is reset so relative strokes cannot continue from erased ink.
        XCTAssertNil(session.inkLayer.activeTool)
        XCTAssertNil(session.inkLayer.activeStrokeID)
        let relMoveCmd = try DesktopCommandSyntax.parseCommandLine("ink pen move +20,+20", pictureBounds: pictureBounds)
        let relMoveInk = try XCTUnwrap(relMoveCmd.ink)
        XCTAssertThrowsError(try session.inkLayer.execute(relMoveInk)) { error in
            XCTAssertEqual(error as? DesktopControlError, .inactiveInkTool(requested: .pen, active: nil))
        }

        // One-shot reset notice appears in the next model turn header and is consumed once.
        session.submitTextPrompt("First turn after MenuBar clear")
        let firstSent = await waitUntil { await transport.sentUserTexts.count == 1 }
        XCTAssertTrue(firstSent)
        let firstPayload = await transport.sentUserTexts[0]
        XCTAssertTrue(
            firstPayload.contains(DesktopSession.userClearedDesktopAnnotationsNoticeText),
            "First turn after clear must include exact reset notice; got:\n\(firstPayload)"
        )
        session.interrupt(playCue: false)

        session.submitTextPrompt("Second turn after MenuBar clear")
        let secondSent = await waitUntil { await transport.sentUserTexts.count == 2 }
        XCTAssertTrue(secondSent)
        let secondPayload = await transport.sentUserTexts[1]
        XCTAssertFalse(
            secondPayload.contains(DesktopSession.userClearedDesktopAnnotationsNoticeText),
            "Reset notice must be strictly one-shot and never repeat on subsequent turns"
        )
        session.interrupt(playCue: false)

        // 2. Composer right-click `"清除屏幕标注"` path (`state.requestClearDesktopAnnotations()`) clears canonically too.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen red 5 600,300 720,380", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 500,140,640,220 orange id composer_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(state.hasDesktopAnnotations)

        state.requestClearDesktopAnnotations()
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.hasDesktopAnnotations)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).isEmpty)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1, "Only canvas stroke remains")
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["board"], "Floating Canvas preserved across Composer clear")
    }

    // MARK: - 4. Stop Voice Session & 3-Tier Double-Escape Lifecycle

    @MainActor
    func testStopVoiceSessionClearsAllDesktopAnnotationsWhilePreservingFloatingCanvases() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, _, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        let commands = [
            #"canvas open id board title "Board" 40,40,340,240"#,
            "box 60,60,160,140 cyan id canvas_box canvas board",
            "ink pen yellow 4 80,100 140,150",
            "ink text1 white 16 90,180:Canvas Keep",
            // Desktop annotations to be wiped on stopVoiceSession().
            "ink pen pink 5 560,200 680,260",
            "box 500,120,660,220 red id voice_box",
            "platter 740,120,1060,260 id voice_platter",
            "label 760,150 white id voice_lbl : Voice Card",
            "ink text1 white 18 520,380:Voice Pill",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.isVoiceActive)
        XCTAssertFalse(state.hasDesktopAnnotations)
        XCTAssertTrue(state.visibleDesktopShapes.isEmpty)
        XCTAssertTrue(state.visibleDesktopLabels.isEmpty)
        XCTAssertTrue(state.visibleDesktopPlatters.isEmpty)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).isEmpty)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: displayID).count, 1, "Canvas ink stroke preserved")
        XCTAssertEqual(session.inkLayer.texts(forDisplay: displayID).map(\.text), ["Canvas Keep"])
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["board"])
        XCTAssertEqual(state.shapes(forCanvas: "board").count, 2)
    }

    @MainActor
    func testDoubleEscapeBusyInterruptsWithoutClearingAndIdleClearsDesktopAnnotationsWithResetNotice() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, transport, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }

        let commands = [
            #"canvas open id board title "Board" 40,40,340,240"#,
            "box 60,60,160,140 cyan id canvas_box canvas board",
            "ink pen pink 5 560,200 680,260",
            "box 500,120,660,220 red id keep_when_busy",
            "platter 740,120,1060,260 id busy_platter",
            "label 760,150 white id busy_lbl : Keep Reading",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        // 1. Busy state: start an active running task and trigger Double-Escape -> interrupts ONLY, preserves annotations.
        state.isVoiceActive = true
        session.submitTextPrompt("Run long action")
        let turnSent = await waitUntil { await transport.sentUserTexts.count == 1 }
        XCTAssertTrue(turnSent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 5000\n"))
        let runnerActive = await waitUntil { await MainActor.run { session.isCommandRunnerActive } }
        XCTAssertTrue(runnerActive)

        // Synthetic Escape (e.g., agent `press esc` in Spotlight) must NEVER trigger Double-Escape.
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, isSynthetic: true, timestamp: 100.0))
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, isSynthetic: true, timestamp: 100.10))
        XCTAssertTrue(session.isCommandRunnerActive)

        // Physical Double-Escape within window interrupts active task WITHOUT clearing desktop annotations.
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 101.00))
        XCTAssertTrue(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 101.25))

        XCTAssertFalse(session.isCommandRunnerActive, "Double-Escape while busy must interrupt active task")
        XCTAssertTrue(state.isVoiceActive, "Double-Escape interrupt must keep voice session active")
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.shapeID == "keep_when_busy" }),
            "Double-Escape while busy must NOT clear desktop vector shapes"
        )
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: displayID).count, 1, "Double-Escape while busy must NOT clear ink")
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "busy_platter" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "busy_lbl" }))

        // 1b. Clicking Stop (`stopAll`) while a task is actively running also preserves desktop annotations.
        session.submitTextPrompt("Another long action")
        let secondRunSent = await waitUntil { await transport.sentUserTexts.count == 2 }
        XCTAssertTrue(secondRunSent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 5000\n"))
        let runnerActive2 = await waitUntil { await MainActor.run { session.isCommandRunnerActive } }
        XCTAssertTrue(runnerActive2)

        session.stopAll(triggerConsolidation: false, playCue: false)
        XCTAssertFalse(session.isCommandRunnerActive)
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.shapeID == "keep_when_busy" }),
            "stopAll while busy must preserve desktop annotations so user can finish reading"
        )
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "busy_platter" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "busy_lbl" }))
        state.isVoiceActive = true

        // 2. Composing guard: Double-Escape while inline text composing must be ignored (does not clear annotations).
        state.phase = .composing
        state.isTextComposing = true
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 150.00))
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 150.20))
        XCTAssertTrue(state.hasDesktopAnnotations)

        // 3. Idle state (`!hasActiveTurn`, `!isTextComposing`): Double-Escape clears desktop annotations cleanly
        //    while keeping voice active, preserving floating Canvas, and emitting the one-shot reset notice.
        state.isTextComposing = false
        state.phase = .listening
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 200.00))
        XCTAssertTrue(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 200.40))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.isVoiceActive, "Idle Double-Escape must keep voice session active")
        XCTAssertFalse(state.hasDesktopAnnotations)
        XCTAssertTrue(state.visibleDesktopShapes.isEmpty)
        XCTAssertTrue(state.visibleDesktopLabels.isEmpty)
        XCTAssertTrue(state.visibleDesktopPlatters.isEmpty)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).isEmpty)
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: displayID).isEmpty)
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["board"], "Idle Double-Escape must preserve floating Canvas")
        XCTAssertEqual(state.shapes(forCanvas: "board").map(\.shapeID), ["canvas_box"])

        // Next turn receives the one-shot reset notice (and consumes it once).
        session.submitTextPrompt("Turn after idle Double-Escape")
        let postClearSent = await waitUntil { await transport.sentUserTexts.count == 3 }
        XCTAssertTrue(postClearSent)
        let postClearText = await transport.sentUserTexts[2]
        XCTAssertTrue(
            postClearText.contains(DesktopSession.userClearedDesktopAnnotationsNoticeText),
            "Idle Double-Escape clear must inject one-shot reset notice into next turn header"
        )
        session.interrupt(playCue: false)

        session.submitTextPrompt("Subsequent turn")
        let thirdSent = await waitUntil { await transport.sentUserTexts.count == 4 }
        XCTAssertTrue(thirdSent)
        let thirdText = await transport.sentUserTexts[3]
        XCTAssertFalse(thirdText.contains(DesktopSession.userClearedDesktopAnnotationsNoticeText))
        session.interrupt(playCue: false)
    }

    // MARK: - 5. Round-1 Adversarial Review Regressions (P1-1..P1-5 & P2-1..P2-2)

    @MainActor
    func testTranscriptionConnectErrorStopVoiceSessionPreservesDesktopAnnotationsAndEmitsNoUserClearNotice() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, transport, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        let commands = [
            "box 500,120,660,220 red id err_box",
            "ink pen pink 5 560,260 680,320",
            "platter 740,120,1040,240 id err_platter",
            "label 760,150 white id err_lbl : Keep On Error",
            "ink text1 white 18 520,400:Keep Pill On Error",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // Simulate transport/transcription connect failure (exact path in DesktopSession.handleRealtimeEvent).
        session.dispatchEventForTesting(.error("\(RealtimeEvent.transcriptionConnectErrorPrefix) 503"))
        let stopped = await waitUntil { await MainActor.run { !state.isVoiceActive } }
        XCTAssertTrue(stopped)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "err_box" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: displayID).count, 1)
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "err_platter" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "err_lbl" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Keep Pill On Error" }))
        XCTAssertNil(
            session.pendingUserClearedAnnotationsNotice,
            "Error-triggered voice teardown must NEVER fabricate a user-cleared reset notice"
        )

        session.submitTextPrompt("Check header after transcription error")
        let sent = await waitUntil { await transport.sentUserTexts.count == 1 }
        XCTAssertTrue(sent)
        let payload = await transport.sentUserTexts[0]
        XCTAssertFalse(payload.contains(DesktopSession.userClearedDesktopAnnotationsNoticeText))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testBusyLocalEscapePlusAsyncEventTapObservationDoesNotArmIdleDoubleEscapeClear() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, transport, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }
        state.onInterrupt = { [weak session] in session?.interrupt(playCue: false) }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 500,120,660,220 red id busy_sync_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        session.submitTextPrompt("Long running task")
        let sent = await waitUntil { await transport.sentUserTexts.count == 1 }
        XCTAssertTrue(sent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 5000\n"))
        let running = await waitUntil { await MainActor.run { session.isCommandRunnerActive } }
        XCTAssertTrue(running)
        state.phase = .working

        // 1. Synchronous local Esc interrupts the busy task (phase becomes idle).
        XCTAssertTrue(menuBar.handleLocalKeyDown(keyCode: 53, timestamp: 100.001))
        XCTAssertFalse(session.isCommandRunnerActive)
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "busy_sync_box" }))

        // 2. Async EventTap observation of that SAME keypress arrives right after phase flipped idle.
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 100.000))

        // 3. A single idle Esc 250ms later must NOT pair with the busy Esc or clear desktop annotations.
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 100.250))
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.shapeID == "busy_sync_box" }),
            "Async EventTap echo of a busy Esc must never arm idle Double-Escape clear"
        )

        // 4. An intentional second idle Esc within the 650ms window now clears desktop annotations.
        XCTAssertTrue(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 100.450))
        XCTAssertFalse(state.hasDesktopAnnotations)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).isEmpty)
    }

    @MainActor
    func testComposingLocalEscapeResetsDetectorSoPriorAndPostEscDoNotPairToClear() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, _, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 500,120,660,220 red id compose_guard_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Press 1st idle Esc before entering inline text composing.
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 300.00))

        // Enter composing and press Esc via local monitor -> must reset detector AND suppress async EventTap echo.
        state.isTextComposing = true
        XCTAssertFalse(menuBar.handleLocalKeyDown(keyCode: 53, timestamp: 300.150))

        // Exit composing and immediately receive the delayed async EventTap echo of that SAME composing Esc.
        state.isTextComposing = false
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 300.149))

        // A subsequent single idle Esc within 650ms must NOT pair with either pre-composing Esc or the suppressed echo!
        XCTAssertFalse(menuBar.handleObservedKeyDown(keyCode: 53, timestamp: 300.350))
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.shapeID == "compose_guard_box" }),
            "Composing Esc and its delayed EventTap echo must never rearm idle Double-Escape clear"
        )
    }

    @MainActor
    func testOverlappingPlatterPreservesLabelAnchoredInPlatterAWithCenterInPlatterB() async throws {
        let displayID: CGDirectDisplayID = 301
        let (state, session, _, _, cleanup) = try makeSession(displayID: displayID, screenRect: screenRect2x)
        defer { cleanup() }

        // Platter A: x=100..300; Platter B: x=200..450 (overlap on 200..300).
        // `bridge_lbl` is anchored at x=180 (inside A, outside B) with width >120 so its center (midX > 240) lies inside B.
        let commands = [
            "platter 100,100,300,300 id platter_a",
            "platter 200,100,450,300 id platter_b",
            "label 110,120 white id only_a : A",
            "label 180,180 white id bridge_lbl : Belongs to Platter B Card",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.removeGlassPlatter(id: "platter_a", desktopBounds: screenRect2x))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertFalse(state.glassPlatters.contains(where: { $0.id == "platter_a" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "only_a" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "only_a" }))
        XCTAssertTrue(
            state.floatingLabels.contains(where: { $0.id == "bridge_lbl" }),
            "Canonical DesktopDrawingOverlay must be the single source of truth: label whose center is in surviving Platter B must survive closing Platter A"
        )
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "bridge_lbl" }))

        // Closing Platter B now cleanly removes `bridge_lbl` too.
        XCTAssertTrue(state.removeGlassPlatter(id: "platter_b", desktopBounds: screenRect2x))
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "bridge_lbl" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "bridge_lbl" }))
    }

    @MainActor
    func testDiagonalAndDistantStrokeStaySeparateClustersExactSegmentHoverAndHiddenCloseRectDoesNotTrigger() async throws {
        let display = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let visible = CGRect(x: 0, y: 38, width: 1280, height: 700)

        let diagonal = DrawnShape(
            kind: .pen,
            color: .parse("cyan"),
            lineWidth: 4,
            points: [CGPoint(x: 100, y: 100), CGPoint(x: 700, y: 700)],
            shapeID: "ink_diag0001",
            displayID: 301
        )
        let distantShort = DrawnShape(
            kind: .pen,
            color: .parse("yellow"),
            lineWidth: 4,
            points: [CGPoint(x: 110, y: 680), CGPoint(x: 135, y: 680)],
            shapeID: "ink_short001",
            displayID: 301
        )

        // 1. Broad-phase AABBs overlap completely, yet exact polyline segment distance (~385pt) >> 36pt -> 2 separate clusters!
        let clusters = InkCloseHitTester.inkClusters(from: [diagonal, distantShort])
        XCTAssertEqual(
            clusters.count,
            2,
            "Long diagonal (100,100)->(700,700) and distant stroke (110,680)->(135,680) must NOT false-merge"
        )

        // 2. Hovering empty space inside diagonal's own AABB returns nil (exact point-to-segment distance).
        let emptyInsideAABB = InkCloseHitTester.hitTest(
            cursorCGPoint: CGPoint(x: 150, y: 580),
            shapes: [diagonal, distantShort],
            labels: [],
            displayBounds: display,
            visibleBounds: visible
        )
        XCTAssertNil(emptyInsideAABB, "Empty whitespace inside diagonal stroke AABB must not trigger hover ×")

        // 3. Hovering virtual closeRect while panel is hidden (activeTarget == nil) must NOT trigger hover from scratch!
        let diagCloseCenter = InkCloseHitTester.closeButtonCenterCG(
            for: diagonal.screenBounds,
            displayBounds: display,
            visibleBounds: visible
        )
        let hiddenCloseCornerMiss = InkCloseHitTester.hitTest(
            cursorCGPoint: diagCloseCenter,
            shapes: [diagonal, distantShort],
            labels: [],
            displayBounds: display,
            visibleBounds: visible,
            activeTarget: nil
        )
        XCTAssertNil(hiddenCloseCornerMiss, "Hidden virtual closeRect must not conjure hover × out of empty space")

        // 4. Hovering the actual diagonal ink line hits `ink_diag0001`; once active, hovering its closeRect stays active.
        let diagHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 400, y: 406),
                shapes: [diagonal, distantShort],
                labels: [],
                displayBounds: display,
                visibleBounds: visible
            )
        )
        guard case .inkCluster(let diagKey, let diagIDs, _, _) = diagHit else {
            return XCTFail("Expected .inkCluster hit on diagonal stroke")
        }
        XCTAssertEqual(diagKey, "ink_cluster:ink_diag0001")
        XCTAssertEqual(diagIDs, [diagonal.id])

        let activeCloseCornerHit = InkCloseHitTester.hitTest(
            cursorCGPoint: diagCloseCenter,
            shapes: [diagonal, distantShort],
            labels: [],
            displayBounds: display,
            visibleBounds: visible,
            activeTarget: diagHit
        )
        XCTAssertEqual(activeCloseCornerHit, diagHit, "Visible active target's closeRect must stay hit-testable")

        // 4b. A newer higher-z-order dot placed right at `diagCloseCenter` must NOT steal hover away from `activeTarget`'s visible `×`.
        let newerDotAtClose = DrawnShape(
            kind: .pen,
            color: .parse("red"),
            lineWidth: 6,
            points: [diagCloseCenter],
            shapeID: "ink_newdot01",
            displayID: 301
        )
        let activePinnedOverNewerDot = InkCloseHitTester.hitTest(
            cursorCGPoint: diagCloseCenter,
            shapes: [diagonal, distantShort, newerDotAtClose],
            labels: [],
            displayBounds: display,
            visibleBounds: visible,
            activeTarget: diagHit
        )
        XCTAssertEqual(
            activePinnedOverNewerDot,
            diagHit,
            "Active target's visible closeRect must take priority before scanning higher-z-order strokes/dots"
        )

        // 5. P2 checks: ink bg-only state is eligible for idle Double-Escape clear, and clearing active streaming ink text1 sets dismissedStreamingText1 = true.
        let (state, session, _, _, cleanup) = try makeSession(displayID: 301, screenRect: screenRect2x)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg on black", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(session.inkLayer.background.isOn)
        XCTAssertEqual(session.handleDoubleEscape(), .clearedDesktopAnnotations)
        XCTAssertFalse(session.inkLayer.background.isOn, "Idle Double-Escape must also clear ink background tint state")

        let streamID = UUID()
        let preview = DesktopCommandSyntax.PartialInkText1Preview(
            color: "white",
            size: 18,
            point: SkydiveAppEvent.Point(x: 300, y: 200),
            text: "Streaming answer..."
        )
        XCTAssertTrue(session.projectStreamingInkText1(id: streamID, preview: preview))
        session.replyState.activeStreamingInkText = DesktopSession.ReplyTurnState.ActiveStreamingInkText(
            id: streamID,
            lastText: "Streaming answer...",
            point: preview.point,
            color: preview.color,
            size: preview.size
        )
        session.clearDesktopAnnotationsByUser()
        XCTAssertNil(session.replyState.activeStreamingInkText)
        XCTAssertTrue(
            session.replyState.dismissedStreamingText1,
            "Clearing desktop annotations during streaming ink text1 must latch dismissedStreamingText1 to prevent resurrection"
        )
        _ = state
    }

    // MARK: - 6. Issue #88: Unified Spatial Clustering across Mixed Shapes + Ink & Transparent Close Panel

    @MainActor
    func testUnifiedSpatialClusterMergesMixedCirclesLineAndInkFlowerDismissesAtomicallyAndRendersTransparentClosePanel() async throws {
        let display1: CGDirectDisplayID = 301
        let display2: CGDirectDisplayID = 302
        let screen2 = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
        // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
        let (state, session, panel, _, cleanup) = try makeSession(displayID: display1, screenRect: screenRect2x)
        defer { cleanup() }

        // Mixed flower on the right side (6 circles + 1 line + 2 ink pen strokes = 9 elements),
        // all within <= 36pt screen edge-to-edge gap on Display 1 (including explicit and auto IDs).
        let flowerCommands: [String] = [
            // 1 center circle + 5 petal circles around (800, 260) in picture coords -> (1600, 520) screen coords
            "circle 800,260,18 yellow fill yellow id flower_center",
            "circle 800,224,18 pink fill pink id petal_top",
            "circle 834,248,18 pink fill pink id petal_tr",
            "circle 821,289,18 pink fill pink",
            "circle 779,289,18 pink fill pink",
            "circle 766,248,18 pink fill pink",
            // 1 green stem line connecting directly under the petals
            "line 800,305,800,420 green width 5 id flower_stem",
            // 2 freehand ink pen leaves attached to the stem
            "ink pen green 4 798,355 765,338 758,352 796,368",
            "ink pen green 4 802,370 835,352 842,366 804,382",
            // Distant unrelated circle (> 400pt away on the left) — must stay untouched!
            "circle 140,180,30 orange fill orange id distant_sun",
        ]
        for line in flowerCommands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: display1).count, 8, "6 flower circles + 1 stem line + 1 distant sun")
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 2, "2 ink pen leaves")
        XCTAssertEqual(state.visibleDesktopShapes.count, 10)

        let distantSun = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.shapeID == "distant_sun" }))
        let flowerShapes = state.visibleDesktopShapes.filter { $0.id != distantSun.id }
        XCTAssertEqual(flowerShapes.count, 9)
        let expectedFlowerUUIDs = Set(flowerShapes.map(\.id))

        // 1. Unified Union-Find clusters all 9 mixed elements into ONE cluster, keeping distant_sun separate.
        let clusters = InkCloseHitTester.inkClusters(from: state.visibleDesktopShapes)
        XCTAssertEqual(clusters.count, 2, "Mixed 6 circles + 1 line + 2 ink leaves must merge into 1 cluster while distant_sun stays separate")
        let flowerCluster = try XCTUnwrap(clusters.first(where: { $0.shapeIDs.count == 9 }))
        XCTAssertEqual(Set(flowerCluster.shapeIDs), expectedFlowerUUIDs)
        XCTAssertEqual(flowerCluster.strokeBounds.count, 9)

        // 2. Attachment-scope isolation: an overlapping shape pinned to a different `attachedAppPID`
        //    must NOT merge with the unattached desktop flower cluster.
        let otherAppOverlay = DrawnShape(
            kind: .rect,
            color: .parse("cyan"),
            rect: CGRect(x: 1580, y: 500, width: 80, height: 60),
            shapeID: "other_app_box",
            attachedAppPID: 7777,
            displayID: display1
        )
        let clustersWithOtherPID = InkCloseHitTester.inkClusters(from: state.visibleDesktopShapes + [otherAppOverlay])
        XCTAssertEqual(clustersWithOtherPID.count, 3, "Shape pinned to a distinct attachedAppPID must not merge into desktop flower cluster")
        XCTAssertEqual(
            Set(clustersWithOtherPID.first(where: { $0.shapeIDs.count == 9 })?.shapeIDs ?? []),
            expectedFlowerUUIDs
        )

        // 3. Exact geometry guard: a long diagonal vector `line` must NOT false-merge with a distant `circle`
        //    sitting inside the diagonal line's empty AABB corner.
        let diagLine = DrawnShape(
            kind: .line,
            color: .parse("cyan"),
            lineWidth: 4,
            startPoint: CGPoint(x: 100, y: 100),
            endPoint: CGPoint(x: 700, y: 700),
            shapeID: "diag_line",
            displayID: display1
        )
        let distantCornerCircle = DrawnShape(
            kind: .circle,
            color: .parse("yellow"),
            lineWidth: 3,
            center: CGPoint(x: 140, y: 660),
            radius: 20,
            shapeID: "corner_circle",
            displayID: display1
        )
        XCTAssertEqual(
            InkCloseHitTester.inkClusters(from: [diagLine, distantCornerCircle]).count,
            2,
            "Long diagonal vector line must use exact segment distance and never false-merge with a distant circle in its empty AABB corner"
        )
        XCTAssertNil(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 160, y: 560),
                shapes: [diagLine],
                labels: [],
                displayBounds: screenRect2x
            ),
            "Hovering empty whitespace inside a diagonal vector line's AABB must not false-hit"
        )

        // 4. Hovering a circle petal, the stem line, OR an ink leaf all return the EXACT SAME 9-element `.inkCluster`!
        let petalShape = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.shapeID == "petal_top" }))
        let stemShape = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.shapeID == "flower_stem" }))
        let leafShape = try XCTUnwrap(state.visibleDesktopShapes.first(where: { $0.kind == .pen }))

        let probePoints: [(String, CGPoint)] = [
            ("petal circle", CGPoint(x: petalShape.screenBounds.midX, y: petalShape.screenBounds.midY)),
            ("stem line", CGPoint(x: stemShape.screenBounds.midX, y: stemShape.screenBounds.midY)),
            ("ink leaf", CGPoint(x: leafShape.screenBounds.midX, y: leafShape.screenBounds.midY)),
        ]
        var flowerHitForDismiss: InkCloseTarget?
        for (label, pt) in probePoints {
            let hit = try XCTUnwrap(
                InkCloseHitTester.hitTest(
                    cursorCGPoint: pt,
                    shapes: state.visibleDesktopShapes,
                    labels: [],
                    platters: [],
                    displayBounds: screenRect2x
                ),
                "Hovering \(label) must hit the unified flower cluster"
            )
            guard case .inkCluster(let key, let ids, _, let memberBounds) = hit else {
                return XCTFail("Hovering \(label) must return .inkCluster, got \(hit)")
            }
            XCTAssertEqual(key, flowerCluster.key)
            XCTAssertEqual(Set(ids), expectedFlowerUUIDs, "Hovering \(label) must target all 9 mixed flower elements")
            XCTAssertEqual(memberBounds.count, 9)
            flowerHitForDismiss = hit
        }

        // Hovering the isolated distant sun still returns its own `.shapeGroup` (`id:distant_sun`)!
        let sunHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: distantSun.screenBounds.midX, y: distantSun.screenBounds.midY),
                shapes: state.visibleDesktopShapes,
                labels: [],
                platters: [],
                displayBounds: screenRect2x
            )
        )
        guard case .shapeGroup(let sunKey, let sunIDs, _) = sunHit else {
            return XCTFail("Isolated distant vector circle should return .shapeGroup, got \(sunHit)")
        }
        XCTAssertEqual(sunKey, "id:distant_sun")
        XCTAssertEqual(sunIDs, [distantSun.id])

        // 5. Clicking the single `×` erases ALL 7 vector flower drawings + BOTH ink leaves atomically,
        //    leaving `distant_sun` intact, with zero resurrection across Display 1 -> Display 2 -> Display 1!
        panel.dismissInkCloseTargetForTesting(try XCTUnwrap(flowerHitForDismiss))
        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: display1).map(\.id), ["distant_sun"])
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: display1).isEmpty)
        XCTAssertEqual(state.drawnShapes.map(\.shapeID), ["distant_sun"])

        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: screen2)
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame2.geometry))
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(state.shapes(forDisplay: display2).isEmpty)
        XCTAssertEqual(state.shapes(forDisplay: display1).map(\.shapeID), ["distant_sun"])

        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screenRect2x)
        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame1.geometry))
        session.syncDrawingOverlayToAppStateForTesting()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: display1).map(\.id), ["distant_sun"])
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: display1).isEmpty, "Dismissed mixed flower ink leaves must never resurrect")
        XCTAssertEqual(state.drawnShapes.map(\.shapeID), ["distant_sun"], "Distant sun >36pt away must remain untouched")

        // 6. Clean circular `×` button panel contract: transparent NSPanel + NSHostingView with
        //    shadow padding so SwiftUI's circular drop shadow never clips into a grey square box.
        let closePanel = panel.inkClosePanelForTesting
        XCTAssertFalse(closePanel.isOpaque, "InkClosePanel must be non-opaque")
        XCTAssertEqual(closePanel.backgroundColor, .clear, "InkClosePanel backgroundColor must be .clear")
        XCTAssertFalse(closePanel.hasShadow, "InkClosePanel must disable NSWindow square shadow")
        XCTAssertEqual(closePanel.frame.width, InkCloseHitTester.closePanelSize, accuracy: 0.5)
        XCTAssertEqual(closePanel.frame.height, InkCloseHitTester.closePanelSize, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(
            InkCloseHitTester.closePanelSize,
            InkCloseHitTester.closeButtonSize + 16,
            "InkClosePanel must provide ample transparent padding around the 24x24 circle so its circular shadow never clips into a square"
        )
        let hostView = try XCTUnwrap(closePanel.contentView)
        XCTAssertFalse(hostView.isOpaque, "InkClosePanel hostingView must be non-opaque")
        XCTAssertNil(hostView.layer?.backgroundColor, "InkClosePanel hostingView layer backgroundColor must be nil")
        XCTAssertEqual(hostView.layer?.isOpaque, false)

        // 7. Playbook B P1 #4: Hollow circle & hollow rectangle use outline perimeter distance (NOT filled interior!).
        let hollowRing = DrawnShape(
            kind: .circle,
            color: .parse("cyan"),
            fillColor: nil,
            lineWidth: 4,
            fillOpacity: 0.0,
            center: CGPoint(x: 500, y: 500),
            radius: 150,
            shapeID: "hollow_ring",
            displayID: display1
        )
        let centerInteriorStroke = DrawnShape(
            kind: .pen,
            color: .parse("yellow"),
            lineWidth: 4,
            points: [CGPoint(x: 495, y: 500), CGPoint(x: 505, y: 500)], // 145pt from the radius-150 rim!
            shapeID: "ink_center01",
            displayID: display1
        )
        XCTAssertEqual(
            InkCloseHitTester.inkClusters(from: [hollowRing, centerInteriorStroke]).count,
            2,
            "Hollow radius-150pt circle must NOT swallow an unrelated interior pen stroke >140pt from its rim"
        )
        let nearRimStroke = DrawnShape(
            kind: .pen,
            color: .parse("pink"),
            lineWidth: 4,
            points: [CGPoint(x: 630, y: 500), CGPoint(x: 642, y: 500)], // 8pt from the radius-150 rim!
            shapeID: "ink_nearrim1",
            displayID: display1
        )
        XCTAssertEqual(
            InkCloseHitTester.inkClusters(from: [hollowRing, nearRimStroke]).count,
            1,
            "Hollow circle must still merge with a stroke within 36pt of its ring perimeter"
        )
        let hollowFrame = DrawnShape(
            kind: .rect,
            color: .parse("red"),
            fillColor: nil,
            lineWidth: 4,
            fillOpacity: 0.0,
            rect: CGRect(x: 100, y: 100, width: 600, height: 500),
            shapeID: "hollow_frame",
            displayID: display1
        )
        let interiorBoxStroke = DrawnShape(
            kind: .pen,
            color: .parse("green"),
            lineWidth: 4,
            points: [CGPoint(x: 390, y: 350), CGPoint(x: 410, y: 350)], // >=240pt from all 4 border edges!
            shapeID: "ink_inbox001",
            displayID: display1
        )
        XCTAssertEqual(
            InkCloseHitTester.inkClusters(from: [hollowFrame, interiorBoxStroke]).count,
            2,
            "Hollow rectangle must use its 4 border segments and never swallow an unrelated interior stroke"
        )

        // 8. Playbook B P1 #5: Active `faceTrackingOffsets` must be applied BEFORE spatial Union-Find clustering
        //    so a face-tracked shape that moved 300pt away separates from an originally adjacent stationary shape.
        let stationaryShape = DrawnShape(
            kind: .pen,
            color: .parse("cyan"),
            lineWidth: 4,
            points: [CGPoint(x: 200, y: 200), CGPoint(x: 240, y: 200)],
            shapeID: "ink_stat0001",
            displayID: display1,
            trackFace: false
        )
        let faceTrackedShape = DrawnShape(
            kind: .pen,
            color: .parse("magenta"),
            lineWidth: 4,
            points: [CGPoint(x: 246, y: 200), CGPoint(x: 286, y: 200)], // 6pt base gap when offset == .zero
            shapeID: "ink_face0001",
            displayID: display1,
            trackFace: true,
            faceAnchorID: "ink_face0001"
        )
        XCTAssertEqual(
            InkCloseHitTester.inkClusters(from: [stationaryShape, faceTrackedShape], faceTrackingOffsets: [:]).count,
            1,
            "Adjacent stationary + face-tracked shapes merge at zero offset"
        )
        let driftedOffsets: [String: CGSize] = ["ink_face0001": CGSize(width: 300, height: 0)]
        let driftedClusters = InkCloseHitTester.inkClusters(
            from: [stationaryShape, faceTrackedShape],
            faceTrackingOffsets: driftedOffsets
        )
        XCTAssertEqual(
            driftedClusters.count,
            2,
            "Face-tracked shape moved 300pt away must separate from stationary shape at its old origin"
        )
        let driftedHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 566, y: 200),
                shapes: [stationaryShape, faceTrackedShape],
                labels: [],
                displayBounds: screenRect2x,
                faceTrackingOffsets: driftedOffsets
            )
        )
        guard case .inkCluster(_, let driftedHitIDs, let driftedBounds, _) = driftedHit else {
            return XCTFail("Expected separated .inkCluster for drifted face-tracked shape, got \(driftedHit)")
        }
        XCTAssertEqual(driftedHitIDs, [faceTrackedShape.id], "Hovering drifted face-tracked shape must NOT include stationary shape 300pt away")
        XCTAssertEqual(driftedBounds.minX, 546, accuracy: 3.0)

        // Stale-× guard: if the user hovered the 2-member cluster at zero offset and then `faceTrackedShape`
        // moved 300pt away before the user clicked the stale `×`, `dismiss` MUST reject the stale target
        // (matching exact `shapeIDs`, not only `key`) and NEVER delete the separated face-tracked member!
        state.addShape(stationaryShape)
        state.addShape(faceTrackedShape)
        state.faceTrackingOffsets = [:]
        let preDriftHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 220, y: 200),
                shapes: [stationaryShape, faceTrackedShape],
                labels: [],
                displayBounds: screenRect2x,
                faceTrackingOffsets: [:]
            )
        )
        panel.setInkCloseTargetForTesting(preDriftHit, displayID: display1)
        state.faceTrackingOffsets = driftedOffsets
        panel.dismissInkCloseTargetForTesting(preDriftHit)
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.id == faceTrackedShape.id }),
            "Clicking a stale hover × after a face-tracked member moved 300pt away must NEVER delete the separated member"
        )
        XCTAssertTrue(
            state.drawnShapes.contains(where: { $0.id == stationaryShape.id }),
            "Stale cluster target whose live member set changed must be rejected cleanly instead of partially firing"
        )
    }
}
