import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class DSLCanvasAndColorFixesTests: XCTestCase {

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    @MainActor
    private func makeSession(
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440),
        imageWidth: Int = 1280,
        imageHeight: Int = 720
    ) -> (state: AppState, session: DesktopSession, transport: SharedMockRealtimeTransport, cleanup: () -> Void) {
        let suiteName = "skydive.dslfixes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let state = AppState(userDefaults: defaults)
        let transport = SharedMockRealtimeTransport()
        let frame = makeSharedSyntheticFrame(
            screenRect: screenRect,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("Keynote", "com.apple.iWork.Keynote", 505) },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        session.updateCoordinateSpace(from: frame)
        return (state, session, transport, { defaults.removePersistentDomain(forName: suiteName) })
    }

    // MARK: - 1. Issue #118: `canvas move id <id> X,Y` Preserves Size & Title

    @MainActor
    func testCanvasMoveTwoArgOriginPreservesSizeAndTitleEndToEndAt2xScale() async throws {
        // Exact Issue #118 command: `canvas move id feedback 635,220` must NOT parse `"635,220"` as `title`
        // or reset bounds to default 720x520.
        let parsedMove = try DesktopCommandSyntax.parseCommandLine(
            "canvas move id feedback 635,220",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(parsedMove.kind, .canvas)
        XCTAssertEqual(parsedMove.canvasOperation, .move)
        XCTAssertEqual(parsedMove.placement?.canvasID, "feedback")
        XCTAssertNil(parsedMove.placement?.title, "2-arg origin X,Y must never be misparsed as title")
        XCTAssertEqual(parsedMove.placement?.x1, 635)
        XCTAssertEqual(parsedMove.placement?.y1, 220)
        XCTAssertNil(parsedMove.placement?.x2)
        XCTAssertNil(parsedMove.placement?.y2)

        // Positional canvas ID form: `canvas move feedback 635,220`
        let positionalMove = try DesktopCommandSyntax.parseCommandLine(
            "canvas move feedback 635,220",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(positionalMove.canvasOperation, .move)
        XCTAssertEqual(positionalMove.placement?.canvasID, "feedback")
        XCTAssertNil(positionalMove.placement?.title)
        XCTAssertEqual(positionalMove.placement?.x1, 635)
        XCTAssertEqual(positionalMove.placement?.y1, 220)

        // End-to-end execution with non-1.0 ptScale (2.0: 1280x720 picture -> 2560x1440 screen).
        let (state, session, _, cleanup) = makeSession()
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id feedback title "Slide Feedback" 80,100,440,360"#,
                pictureBounds: pictureBounds
            )
        )
        let before = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(before.title, "Slide Feedback")
        XCTAssertEqual(before.frame, CGRect(x: 80, y: 100, width: 360, height: 260))

        let moveResult = try await session.executeCommandForTesting(parsedMove)
        XCTAssertTrue(moveResult.summary.contains("Slide Feedback"), moveResult.summary)
        XCTAssertFalse(moveResult.summary.contains("\"635,220\""), moveResult.summary)

        let after = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(after.title, "Slide Feedback", "Title must be preserved on 2-arg canvas move")
        XCTAssertEqual(after.frame.minX, 635, accuracy: 0.01)
        XCTAssertEqual(after.frame.minY, 220, accuracy: 0.01)
        XCTAssertEqual(after.frame.width, 360, accuracy: 0.01, "Existing width must be preserved")
        XCTAssertEqual(after.frame.height, 260, accuracy: 0.01, "Existing height must be preserved")

        let projected = try XCTUnwrap(state.floatingCanvases.first(where: { $0.id == "feedback" }))
        XCTAssertEqual(projected.title, "Slide Feedback")
        XCTAssertEqual(projected.screenRect.minX, 1270, accuracy: 0.5)
        XCTAssertEqual(projected.screenRect.minY, 440, accuracy: 0.5)
        XCTAssertEqual(projected.screenRect.width, 720, accuracy: 0.5)
        XCTAssertEqual(projected.screenRect.height, 520, accuracy: 0.5)

        // 4-arg rect move still updates full bounds while preserving existing title.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "canvas move id feedback 500,140,980,460",
                pictureBounds: pictureBounds
            )
        )
        let afterRectMove = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(afterRectMove.title, "Slide Feedback")
        XCTAssertEqual(afterRectMove.frame, CGRect(x: 500, y: 140, width: 480, height: 320))

        // 2-arg `canvas resize id feedback W,H` preserves origin and title.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "canvas resize id feedback 400,280",
                pictureBounds: pictureBounds
            )
        )
        let afterResize = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(afterResize.title, "Slide Feedback")
        XCTAssertEqual(afterResize.frame, CGRect(x: 500, y: 140, width: 400, height: 280))

        // 2-arg `canvas open` with origin X,Y opens cleanly at (X, Y) without misparsing title.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "canvas open id scratch 200,150",
                pictureBounds: pictureBounds
            )
        )
        let scratch = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "scratch" }))
        XCTAssertEqual(scratch.title, "scratch")
        XCTAssertEqual(scratch.frame.minX, 200, accuracy: 0.01)
        XCTAssertEqual(scratch.frame.minY, 150, accuracy: 0.01)
    }

    func testCanvasMoveClampsToPictureBoundsAndTargetDisplayVisibleFrame() throws {
        let windows = DesktopCanvasWindows(pictureSize: CGSize(width: 1280, height: 720))
        _ = try windows.handle(
            command: try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id feedback title "Notes" 100,100,460,360"#,
                pictureBounds: pictureBounds
            )
        )

        // Move near bottom-right corner of picture -> origin clamps while preserving exact 360x260 size.
        _ = try windows.handle(
            command: try DesktopCommandSyntax.parseCommandLine(
                "canvas move id feedback 1150,600",
                pictureBounds: pictureBounds
            )
        )
        let clamped = try XCTUnwrap(windows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(clamped.title, "Notes")
        XCTAssertEqual(clamped.frame, CGRect(x: 920, y: 460, width: 360, height: 260))

        // AppKit target display `visibleFrame` clamping excludes menu bar (top 25pt) and Dock (bottom 70pt).
        let visibleFrame = CGRect(x: 0, y: 70, width: 1440, height: 805) // maxY = 875
        let underMenuBar = DesktopCanvasPanelController.clampCanvasPanelFrame(
            CGRect(x: 200, y: 600, width: 400, height: 300), // maxY = 900 > 875
            toVisibleFrame: visibleFrame
        )
        XCTAssertEqual(underMenuBar, CGRect(x: 200, y: 575, width: 400, height: 300))

        let underDock = DesktopCanvasPanelController.clampCanvasPanelFrame(
            CGRect(x: 1200, y: 10, width: 400, height: 300), // minY < 70, maxX > 1440
            toVisibleFrame: visibleFrame
        )
        XCTAssertEqual(underDock, CGRect(x: 1040, y: 70, width: 400, height: 300))
    }

    func testCanvasMoveJSONAndInvalidArgumentsRejectedCleanly() throws {
        let windows = DesktopCanvasWindows(pictureSize: CGSize(width: 1280, height: 720))
        _ = try windows.handle(
            command: try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id feedback title "Feedback" 100,120,420,380"#,
                pictureBounds: pictureBounds
            )
        )

        // JSON 2-arg origin move (`x`/`y`)
        let jsonMove = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"canvas","operation":"move","id":"feedback","x":635,"y":220}"#.utf8),
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(jsonMove.canvasOperation, .move)
        XCTAssertEqual(jsonMove.placement?.canvasID, "feedback")
        XCTAssertEqual(jsonMove.placement?.x1, 635)
        XCTAssertEqual(jsonMove.placement?.y1, 220)
        XCTAssertNil(jsonMove.placement?.x2)
        XCTAssertNil(jsonMove.placement?.y2)
        _ = try windows.handle(command: jsonMove)
        let moved = try XCTUnwrap(windows.listCanvases().first(where: { $0.id == "feedback" }))
        XCTAssertEqual(moved.frame, CGRect(x: 635, y: 220, width: 320, height: 260))
        XCTAssertEqual(moved.title, "Feedback")

        // JSON `"canvas"` key alias for canvas ID
        let jsonCanvasAliasMove = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"canvas","operation":"move","canvas":"feedback","x":635,"y":220}"#.utf8),
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(jsonCanvasAliasMove.canvasOperation, .move)
        XCTAssertEqual(jsonCanvasAliasMove.placement?.canvasID, "feedback")
        XCTAssertEqual(jsonCanvasAliasMove.placement?.x1, 635)
        XCTAssertEqual(jsonCanvasAliasMove.placement?.y1, 220)
        _ = try windows.handle(command: jsonCanvasAliasMove)
        XCTAssertEqual(windows.listCanvases().first(where: { $0.id == "feedback" })?.frame, CGRect(x: 635, y: 220, width: 320, height: 260))

        // JSON point-object move
        let jsonPointMove = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"canvas","operation":"move","id":"feedback","point":{"x":500,"y":180}}"#.utf8),
            pictureBounds: pictureBounds
        )
        _ = try windows.handle(command: jsonPointMove)
        XCTAssertEqual(windows.listCanvases().first(where: { $0.id == "feedback" })?.frame, CGRect(x: 500, y: 180, width: 320, height: 260))

        // Invalid / malformed `canvas move`, `canvas resize`, and `canvas open` tokens must reject, never overwrite title.
        let invalidLines = [
            "canvas move id feedback",
            "canvas move id feedback 635,220,900",
            "canvas move id feedback 635,abc",
            "canvas move id feedback -10,220",
            "canvas move id feedback +10,+20",
            "canvas move id feedback 2000,220",
            "canvas move id feedback bogus_token",
            #"canvas move id feedback "635,220""#,
            "canvas move id feedback 635,220 700,300",
            "canvas resize id feedback",
            "canvas resize id feedback 0,300",
            "canvas open id board 100,200,300",
            "canvas open id board 100,abc",
            "canvas open id",
        ]
        for line in invalidLines {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds),
                "Expected parse failure for '\(line)'"
            )
        }

        // JSON invalid `move` payloads
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"canvas","operation":"move","id":"feedback"}"#.utf8),
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"canvas","operation":"move","id":"feedback","x":635}"#.utf8),
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"canvas","operation":"move","id":"feedback","x":2000,"y":220}"#.utf8),
                pictureBounds: pictureBounds
            )
        )

        // Moving a non-existent canvas throws `.targetWindowNotVisible` rather than silently creating a default 720x520 board.
        XCTAssertThrowsError(
            try windows.handle(
                command: try DesktopCommandSyntax.parseCommandLine("canvas move id missing 100,100", pictureBounds: pictureBounds)
            )
        ) { error in
            XCTAssertEqual(error as? DesktopControlError, .targetWindowNotVisible)
        }
    }

    // MARK: - 2. Issue #94: Filled Closed `polyline` End-to-End

    @MainActor
    func testFilledPolylineParsesProjectsAndRejectsTwoPointFillEndToEnd() async throws {
        // Exact Issue #94 leaf-drawing syntax with `fill`.
        let leafCmd = try DesktopCommandSyntax.parseCommandLine(
            "polyline 420,460 360,430 390,480 green fill green width 2 id leaf_left",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(leafCmd.kind, .polyline)
        XCTAssertEqual(leafCmd.points?.count, 3)
        XCTAssertEqual(leafCmd.style?.color, "green")
        XCTAssertEqual(leafCmd.style?.fillColor, "green")
        XCTAssertEqual(leafCmd.style?.width, 2)

        // JSON `polyline` with `fillColor` (and `"fill"`).
        let jsonLeaf = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"polyline","points":[{"x":460,"y":460},{"x":520,"y":430},{"x":490,"y":480}],"color":"green","fillColor":"peach","width":2,"id":"leaf_right"}"#.utf8),
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(jsonLeaf.kind, .polyline)
        XCTAssertEqual(jsonLeaf.style?.fillColor, "peach")

        // Fill-only polyline (no explicit stroke color).
        let fillOnlyCmd = try DesktopCommandSyntax.parseCommandLine(
            "polyline 100,100 180,120 140,190 fill peach id fill_only",
            pictureBounds: pictureBounds
        )
        XCTAssertNil(fillOnlyCmd.style?.color)
        XCTAssertEqual(fillOnlyCmd.style?.fillColor, "peach")

        // Open 2-point polyline without fill remains valid and unclosed.
        let openCmd = try DesktopCommandSyntax.parseCommandLine(
            "polyline 100,100 200,180 yellow width 2 id open_seg",
            pictureBounds: pictureBounds
        )
        XCTAssertNil(openCmd.style?.fillColor)

        // End-to-end projection with non-1.0 ptScale = 2.0 (1280x720 -> 2560x1440).
        let (state, session, _, cleanup) = makeSession()
        defer { cleanup() }

        for cmd in [leafCmd, jsonLeaf, fillOnlyCmd, openCmd] {
            _ = try await session.executeCommandForTesting(cmd)
        }
        session.syncDrawingOverlayToAppStateForTesting()

        let projectedLeft = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "leaf_left" }))
        XCTAssertEqual(projectedLeft.kind, .polyline)
        XCTAssertTrue(projectedLeft.closed, "Filled polyline must auto-close")
        XCTAssertTrue(projectedLeft.hasStroke)
        XCTAssertEqual(projectedLeft.color, DrawnShapeColor.parse("green"))
        XCTAssertEqual(projectedLeft.fillColor, DrawnShapeColor.parse("green"))
        XCTAssertGreaterThan(projectedLeft.fillOpacity, 0.4)
        let leftPts = try XCTUnwrap(projectedLeft.points)
        let expectedLeftPts = [CGPoint(x: 840, y: 920), CGPoint(x: 720, y: 860), CGPoint(x: 780, y: 960)]
        XCTAssertEqual(leftPts.count, expectedLeftPts.count)
        for (actual, expected) in zip(leftPts, expectedLeftPts) {
            XCTAssertEqual(actual.x, expected.x, accuracy: 0.5)
            XCTAssertEqual(actual.y, expected.y, accuracy: 0.5)
        }

        let projectedRight = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "leaf_right" }))
        XCTAssertTrue(projectedRight.closed)
        XCTAssertEqual(projectedRight.fillColor, DrawnShapeColor.parse("peach"))
        XCTAssertEqual(projectedRight.fillColor, DrawnShapeColor.parse("peachpuff"))

        let projectedFillOnly = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "fill_only" }))
        XCTAssertTrue(projectedFillOnly.closed)
        XCTAssertFalse(projectedFillOnly.hasStroke)
        XCTAssertEqual(projectedFillOnly.fillColor, DrawnShapeColor.parse("peach"))
        XCTAssertGreaterThan(projectedFillOnly.fillOpacity, 0.4)

        let projectedOpen = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "open_seg" }))
        XCTAssertFalse(projectedOpen.closed)
        XCTAssertTrue(projectedOpen.hasStroke)
        XCTAssertNil(projectedOpen.fillColor)
        XCTAssertEqual(projectedOpen.fillOpacity, 0.0, accuracy: 1e-9)

        // Closed path builder actually produces a closed subpath.
        let closedPath = InkPathBuilder.polylinePath(
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 60, y: 0), CGPoint(x: 30, y: 50)],
            closed: true,
            smooth: false
        )
        XCTAssertTrue(closedPath.contains(CGPoint(x: 30, y: 20)), "Closed polyline path must enclose interior area")

        // 2-point open segment or degenerate 2-distinct-point polyline with `fill` must be rejected!
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                "polyline 100,100 200,200 green fill green width 2",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                "polyline 100,100 200,200 100,100 green fill green width 2",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"polyline","points":[{"x":100,"y":100},{"x":200,"y":200}],"fill":"green"}"#.utf8),
                pictureBounds: pictureBounds
            )
        )
        // Canonical overlay enforces the same >= 3 distinct points invariant directly.
        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1280, height: 720))
        XCTAssertThrowsError(
            try overlay.apply(
                command: SkydiveAppEvent.Command(
                    kind: .polyline,
                    points: [SkydiveAppEvent.Point(x: 100, y: 100), SkydiveAppEvent.Point(x: 200, y: 200)],
                    style: SkydiveAppEvent.Style(color: "green", fillColor: "green")
                )
            )
        )
    }

    // MARK: - 3. Issue #103: `peach` Alias, Sharp Color Diagnostics & Post-Command Gibberish Guard

    func testPeachColorAliasAndSharpUnknownColorErrorDiagnostics() throws {
        // 148-entry W3C CSS table invariant stays intact.
        XCTAssertEqual(SkydiveNamedColors.cssNamedColorNames.count, 148)

        // `peach` resolves identically to `peachpuff` (`#FFDAB9`).
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("peach"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("PEACH"))
        let peach = DrawnShapeColor.parse("peach")
        let peachpuff = DrawnShapeColor.parse("peachpuff")
        XCTAssertEqual(peach, peachpuff)
        XCTAssertEqual(peach.red, 1.0, accuracy: 1e-12)
        XCTAssertEqual(peach.green, 218.0 / 255.0, accuracy: 1e-12)
        XCTAssertEqual(peach.blue, 185.0 / 255.0, accuracy: 1e-12)

        // Exact Issue #103 Turn 12 command now parses cleanly!
        let circle = try DesktopCommandSyntax.parseCommandLine(
            "circle 530,252,100 fill peach stroke brown width 4",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(circle.kind, .circle)
        XCTAssertEqual(circle.style?.fillColor, "peach")
        XCTAssertEqual(circle.style?.strokeColor, "brown")

        // Unknown colors explicitly name the offending color token for fast self-heal.
        let badColorCases: [(line: String, token: String)] = [
            ("circle 530,252,100 fill notacolor stroke brown width 4", "notacolor"),
            ("circle 530,252,100 fill peach stroke badstroke width 4", "badstroke"),
            ("box 40,40,240,160 weirdcolor width 2", "weirdcolor"),
            ("polyline 100,100 180,120 140,190 green fill bogusfill width 2", "bogusfill"),
            ("platter 40,40,240,160 tint bogustint", "bogustint"),
            ("label 100,100 boguslabel : Hello", "boguslabel"),
        ]
        for entry in badColorCases {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(entry.line, pictureBounds: pictureBounds),
                "Expected error for '\(entry.line)'"
            ) { error in
                let desc = error.localizedDescription
                XCTAssertTrue(
                    desc.contains("Unknown color '\(entry.token)'"),
                    "Error for '\(entry.line)' must name offending color '\(entry.token)', got: \(desc)"
                )
            }
        }

        // JSON shape unknown-color error also names the offending token.
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"circle","cx":530,"cy":252,"r":100,"fill":"notacolor"}"#.utf8),
                pictureBounds: pictureBounds
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("Unknown color 'notacolor'"), error.localizedDescription)
        }
    }

    @MainActor
    func testPostCommandStrayEOSGibberishSuppressedWhileLegitimateProseAndPR140GuardPreserved() async throws {
        // 1. Exact Issue #103 T30 R1 (`waswo he` after `sleep 800`): suppressed in BOTH partial preview and final stream!
        do {
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            var items = parser.feed("Opening the feedback canvas.\n")
            items.append(contentsOf: parser.feed("canvas open 235,125,815,545\nsleep 800\n"))
            items.append(contentsOf: parser.feed("waswo he"))
            XCTAssertEqual(
                parser.currentPartialPreview(),
                .none,
                "Stray post-sleep gibberish 'waswo he' must never flash in partial NarrationCapsule preview"
            )
            items.append(contentsOf: parser.finish())

            let prose = items.compactMap { item -> String? in
                if case .proseLine(let line) = item { return line }
                return nil
            }
            let commands = items.compactMap { item -> SkydiveAppEvent.Command.Kind? in
                if case .command(let cmd) = item { return cmd.kind }
                return nil
            }
            XCTAssertEqual(prose, ["Opening the feedback canvas."])
            XCTAssertEqual(commands, [.canvas, .sleep])
            XCTAssertEqual(parser.suppressedPostCommandLines, ["waswo he"])
        }

        // 2. Exact Issue #103 T61 R1 (`ויע`), `9a855d47` (`THOOK misava`), `b0208571` (`пүтүн`), EOS tokens & post-stop trailing lines.
        let strayCases: [(wire: String, expectedSuppressed: String)] = [
            ("move 500,300\nclick\nsleep 800\nויע", "ויע"),
            ("box 100,100,300,250 blue\nTHOOK misava", "THOOK misava"),
            ("click\nпүтүн", "пүтүн"),
            ("sleep 500\n<|im_end|>", "<|im_end|>"),
            ("click\n...", "..."),
            ("click\nstop\nLate trailing hallucination.", "Late trailing hallucination."),
        ]
        for entry in strayCases {
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            var items: [DesktopCommandSyntax.StreamItem] = []
            for ch in entry.wire {
                items.append(contentsOf: parser.feed(String(ch)))
                if case .prose(let partial) = parser.currentPartialPreview() {
                    XCTFail("Stray gibberish leaked into partial preview '\(partial)' for wire:\n\(entry.wire)")
                }
            }
            items.append(contentsOf: parser.finish())
            let prose = items.compactMap { item -> String? in
                if case .proseLine(let line) = item { return line }
                return nil
            }
            XCTAssertTrue(prose.isEmpty, "Expected zero prose for '\(entry.wire)', got \(prose)")
            XCTAssertEqual(parser.suppressedPostCommandLines, [entry.expectedSuppressed])
        }

        // 3. End-to-end `DesktopSession` verification: `state.streamingAnswer` keeps pre-command narration
        //    and NEVER gets overwritten by trailing `waswo he` after `sleep 800`!
        let (state, session, _, cleanup) = makeSession()
        defer { cleanup() }

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("Opening canvas.\n"))
        XCTAssertEqual(state.streamingAnswer, "Opening canvas.")
        session.dispatchEventForTesting(.assistantTextDelta("canvas open id feedback 235,125,815,545\nsleep 800\n"))
        session.dispatchEventForTesting(.assistantTextDelta("waswo "))
        XCTAssertEqual(state.streamingAnswer, "Opening canvas.", "Partial 'waswo ' must not overwrite NarrationCapsule")
        session.dispatchEventForTesting(.assistantTextDelta("he"))
        session.dispatchEventForTesting(.responseDone)
        XCTAssertEqual(state.streamingAnswer, "Opening canvas.", "Finalized 'waswo he' must not overwrite NarrationCapsule")

        // 4. Legitimate standalone replies, pre-command narration, post-command CJK, and post-command punctuated English stay intact!
        do {
            var standalone = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let sItems = standalone.feed("ok") + standalone.finish()
            XCTAssertEqual(sItems, [.proseLine("ok")])

            var postCJK = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let cjkItems = postCJK.feed("move 440,280\nclick\n已经切好了") + postCJK.finish()
            XCTAssertEqual(cjkItems.last, .proseLine("已经切好了"))

            var postEnglish = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let engItems = postEnglish.feed("canvas move id feedback 635,220\nsleep 800\nMoved the feedback canvas to the right.") + postEnglish.finish()
            XCTAssertEqual(engItems.last, .proseLine("Moved the feedback canvas to the right."))
        }

        // 5. PR #140 compatibility: multiline spill after `text # Heading` STILL locks response and blocks `press cmd+s`!
        do {
            var spillParser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let items = spillParser.feed("text # Heading\nwaswo he\npress cmd+s\n") + spillParser.finish()
            XCTAssertTrue(spillParser.rejectRemainingResponse, "PR #140 multiline spill lock must still fire")
            let hasPress = items.contains { item in
                if case .command(let cmd) = item, cmd.kind == .press { return true }
                return false
            }
            XCTAssertFalse(hasPress, "Trailing press cmd+s must remain blocked on multiline spill")
            let hasError = items.contains { item in
                if case .error = item { return true }
                return false
            }
            XCTAssertTrue(hasError)
        }
    }

    // MARK: - 4. Round-1 Review P1 Edge Cases

    func testJSONCanvasRejectsMalformedNonStringOrBlankIDWithoutMovingActiveCanvas() throws {
        let windows = DesktopCanvasWindows(pictureSize: CGSize(width: 1280, height: 720))
        _ = try windows.handle(
            command: try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id active_board title "Active" 80,90,420,330"#,
                pictureBounds: pictureBounds
            )
        )

        let badPayloads = [
            #"{"command":"canvas","operation":"move","id":123,"x":635,"y":220}"#,
            #"{"command":"canvas","operation":"move","id":"   ","x":635,"y":220}"#,
            #"{"command":"canvas","operation":"move","id":null,"x":635,"y":220}"#,
            #"{"command":"canvas","operation":"move","canvas_id":456,"x":635,"y":220}"#,
            #"{"command":"canvas","operation":"open","id":"   ","x":100,"y":100}"#,
        ]
        for payload in badPayloads {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseAppActionJSON(Data(payload.utf8), pictureBounds: pictureBounds),
                "Expected invalid canvas ID rejection for \(payload)"
            )
        }

        // Direct `DesktopCanvasWindows.handle` with explicit blank `canvasID` must reject rather than move active canvas.
        XCTAssertThrowsError(
            try windows.handle(
                command: SkydiveAppEvent.Command(
                    kind: .canvas,
                    placement: SkydiveAppEvent.Placement(canvasID: "   ", x1: 635, y1: 220),
                    canvasOperation: .move
                )
            )
        )
        let untouched = try XCTUnwrap(windows.listCanvases().first(where: { $0.id == "active_board" }))
        XCTAssertEqual(untouched.frame, CGRect(x: 80, y: 90, width: 340, height: 240))
    }

    func testCollinearFilledPolylineIsRejectedAcrossDSLJSONAndOverlay() throws {
        // 3+ collinear points with `fill` must be rejected across text DSL, JSON, and canonical overlay.
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                "polyline 10,10 20,20 30,30 fill peach",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                "polyline 10,50 40,50 80,50 120,50 green fill green width 2",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"polyline","points":[{"x":10,"y":10},{"x":20,"y":20},{"x":30,"y":30}],"fill":"peach"}"#.utf8),
                pictureBounds: pictureBounds
            )
        )

        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1280, height: 720))
        XCTAssertThrowsError(
            try overlay.apply(
                command: SkydiveAppEvent.Command(
                    kind: .polyline,
                    points: [
                        SkydiveAppEvent.Point(x: 10, y: 10),
                        SkydiveAppEvent.Point(x: 20, y: 20),
                        SkydiveAppEvent.Point(x: 30, y: 30),
                    ],
                    style: SkydiveAppEvent.Style(fillColor: "peach")
                )
            )
        )

        // Self-retracing zero-area polyline (non-collinear vertices yet enclosed Shoelace area == 0) must also be rejected!
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                "polyline 10,10 20,10 20,20 20,10 fill peach",
                pictureBounds: pictureBounds
            )
        )

        // Positive control: a polygon whose first three vertices are collinear but fourth breaks collinearity succeeds.
        let nonDegenerate = try DesktopCommandSyntax.parseCommandLine(
            "polyline 10,10 50,10 100,10 100,80 fill peach",
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(nonDegenerate.style?.fillColor, "peach")
    }

    func testShortPunctuatedPostSleepStatusSentencesArePreserved() {
        for statusLine in ["HTTP 404.", "not sent."] {
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let items = parser.feed("sleep 800\n\(statusLine)\n") + parser.finish()
            let prose = items.compactMap { item -> String? in
                if case .proseLine(let line) = item { return line }
                return nil
            }
            XCTAssertEqual(prose, [statusLine], "Legitimate punctuated post-sleep status '\(statusLine)' must be preserved")
            XCTAssertTrue(parser.suppressedPostCommandLines.isEmpty, "Unexpected suppression for '\(statusLine)'")
        }

        // Clean capitalized short English completions after non-sleep commands stay intact even without trailing period.
        for completion in ["Ready", "All set", "Opened Teams", "Saved the file"] {
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            let items = parser.feed("click\n\(completion)\n") + parser.finish()
            let prose = items.compactMap { item -> String? in
                if case .proseLine(let line) = item { return line }
                return nil
            }
            XCTAssertEqual(prose, [completion], "Clean capitalized completion '\(completion)' must not be suppressed")
            XCTAssertTrue(parser.suppressedPostCommandLines.isEmpty, "Unexpected suppression for '\(completion)'")
        }
    }

    func testUnpunctuatedPostSleepGibberishStillSuppressedWithoutLeakingPreview() {
        for stray in ["waswo he", "ויע", "THOOK misava", "пүтүн"] {
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            _ = parser.feed("sleep 800\n")
            _ = parser.feed(stray)
            XCTAssertEqual(parser.currentPartialPreview(), .none, "Preview must hold back '\(stray)'")
            let tail = parser.finish()
            let prose = tail.compactMap { item -> String? in
                if case .proseLine(let line) = item { return line }
                return nil
            }
            XCTAssertTrue(prose.isEmpty, "Stray '\(stray)' must stay suppressed")
            XCTAssertEqual(parser.suppressedPostCommandLines, [stray])
        }
    }
}
