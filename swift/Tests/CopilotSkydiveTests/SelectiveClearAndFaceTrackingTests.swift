import AppKit
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Private Deterministic Test Doubles

private final class SCFTLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

private actor SCFTMockTransport: RealtimeTransport {
    private(set) var sentTexts: [String] = []
    private(set) var cancelCount: Int = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTexts.append(text)
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTexts.append(text)
    }

    func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
    func createResponse() async throws {}

    func cancelResponse() async {
        cancelCount += 1
    }
}

private final class SCFTMockCaptureStream: DisplayCaptureStream, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func stopSampling() async { lock.withLock { stopped = true } }
}

// MARK: - Selective Clear (#71), Persistent Named Ink Text (#92A) & 30fps Face Tracking (#92B) Tests

final class SelectiveClearAndFaceTrackingTests: XCTestCase {

    // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
    private let screenRect2x = CGRect(x: 0, y: 0, width: 2560, height: 1440)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        luminance: CGFloat = 0.2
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
        ctx.setFillColor(red: luminance, green: luminance, blue: luminance, alpha: 1.0)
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
            thumbnail: [UInt8](repeating: UInt8((luminance * 255.0).rounded()), count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeSyntheticPixelBuffer(width: Int = 64, height: Int = 40) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pb)
    }

    @MainActor
    private func makeSession(
        displayID: CGDirectDisplayID = 701,
        screenRect: CGRect? = nil,
        frontmostBox: SCFTLockedBox<(name: String, bundleID: String, pid: pid_t)>? = nil,
        frameBox: SCFTLockedBox<CapturedFrame>? = nil,
        transport: SCFTMockTransport = SCFTMockTransport(),
        faceAnchorTracker: FaceAnchorTracker? = nil
    ) throws -> (
        state: AppState,
        session: DesktopSession,
        transport: SCFTMockTransport,
        cleanup: () -> Void
    ) {
        _ = NSApplication.shared
        let resolvedScreen = screenRect ?? screenRect2x
        let suiteName = "skydive.test.scft.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        let initialFrame = try frameBox?.value ?? makeDisplayFrame(displayID: displayID, screenRect: resolvedScreen)
        let effectiveFrameBox = frameBox ?? SCFTLockedBox(initialFrame)
        let effectiveFrontmost = frontmostBox ?? SCFTLockedBox(("PhotoApp", "com.example.photo", 5100))

        let env = DesktopEnvironment(
            captureFrame: { _ in effectiveFrameBox.value },
            micPermission: { true },
            audioStart: {},
            frontmostApp: { effectiveFrontmost.value },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            faceAnchorTracker: faceAnchorTracker
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: initialFrame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        session.canvasWindows.pictureSize = CGSize(width: 1280, height: 720)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        session.canvasWindows.setActiveDisplay(displayID)
        state.activeCapturedDisplayID = displayID
        state.activeExternalAppPID = effectiveFrontmost.value.pid
        return (state, session, transport, { defaults.removePersistentDomain(forName: suiteName) })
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

    // MARK: - Part 1: Selective `clear id <NAME> [canvas <CID>]` (Issue #71)

    @MainActor
    func testSelectiveClearDesktopIdDeletesOnlyRingWhilePreserving13InkStrokesAndOtherShapes() async throws {
        let display1: CGDirectDisplayID = 701
        let display2: CGDirectDisplayID = 702
        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screenRect2x)
        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: CGRect(x: 2560, y: 0, width: 1920, height: 1080))
        let frameBox = SCFTLockedBox(frame1)
        let (state, session, _, cleanup) = try makeSession(displayID: display1, frameBox: frameBox)
        defer { cleanup() }

        // 13 freehand desktop ink strokes (reproducing Issue #71 Turn 15 flower).
        let flowerStrokes: [String] = [
            "ink pen yellow 6 330,310 370,310 370,350 330,350 330,310",
            "ink pen pink 5 330,275 350,260 370,275 350,305",
            "ink pen pink 5 375,290 400,295 402,315 374,320",
            "ink pen pink 5 375,335 398,350 388,370 365,348",
            "ink pen pink 5 330,352 350,382 370,352",
            "ink pen pink 5 298,335 322,348 326,320 300,315",
            "ink pen pink 5 302,290 326,305 324,282 306,278",
            "ink pen green 5 350,380 350,460 352,510",
            "ink pen green 4 350,430 315,412 308,426 346,444",
            "ink pen green 4 352,445 388,428 396,442 354,460",
            "ink pen black 3 340,322 342,322",
            "ink pen black 3 360,322 362,322",
            "ink pen black 3 338,334 350,342 362,334",
        ]
        for line in flowerStrokes {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 525,285,100 blue width 6 id ring", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,240,190 red id keep_box", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 13)
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "ring" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_box" }))

        // Selective `clear id ring` deletes ONLY `ring` without calling `inkLayer.reset()`.
        let clearCmd = try DesktopCommandSyntax.parseCommandLine("clear id ring", pictureBounds: pictureBounds)
        XCTAssertEqual(clearCmd.kind, .annotationsClear)
        XCTAssertEqual(clearCmd.placement?.id, "ring")
        XCTAssertNil(clearCmd.placement?.canvasID)

        let completed = try await session.executeCommandForTesting(clearCmd)
        XCTAssertTrue(completed.summary.contains("ring"))

        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == "ring" }), "`ring` must be removed from AppState")
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: display1).contains(where: { $0.id == "ring" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_box" }), "Other vector shapes must survive")
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 13, "All 13 desktop ink strokes must survive `clear id ring`")
        XCTAssertEqual(state.drawnShapes.filter { $0.kind == .pen }.count, 13)

        // Multi-display round-trip Display 1 -> Display 2 -> Display 1: `ring` stays deleted, 13 strokes & `keep_box` stay intact.
        frameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        frameBox.value = frame1
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == "ring" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_box" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 13)

        // Bare `clear` preserves full desktop clear semantics (annotations + ink).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).isEmpty)
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: display1).isEmpty)
        XCTAssertTrue(state.visibleDesktopShapes.isEmpty)
    }

    @MainActor
    func testSelectiveClearCanvasFormsJSONAndStrictCrossTargetIsolation() async throws {
        let display1: CGDirectDisplayID = 701
        let display2: CGDirectDisplayID = 702
        let (state, session, _, cleanup) = try makeSession(displayID: display1)
        defer { cleanup() }

        let setup = [
            #"canvas open id canvas_5 title "Board 5" 40,40,440,340"#,
            #"canvas open id canvas_6 title "Board 6" 500,40,900,340"#,
            "box 60,60,180,140 red id box1 canvas canvas_5",
            "box 200,60,320,140 blue id box2 canvas canvas_5",
            "circle 240,220,30 green id keep_c5 canvas canvas_5",
            "box 540,60,660,140 yellow id box3 canvas canvas_6",
            "box 80,420,220,520 orange id desk_box",
        ]
        for line in setup {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        // Place same-named desktop drawing on Display 2 to prove Display 1 selective clear never leaks across displays.
        session.drawingOverlay.setActiveDisplay(display2)
        _ = try session.drawingOverlay.apply(
            command: try DesktopCommandSyntax.parseCommandLine("box 100,100,220,180 cyan id d2_only", pictureBounds: pictureBounds),
            target: .display(display2)
        )
        session.drawingOverlay.setActiveDisplay(display1)
        session.syncDrawingOverlayToAppStateForTesting()

        // Negative controls: wrong target must miss without cross-target deletion.
        let wrongCanvasMiss = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id box3 canvas canvas_5", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(wrongCanvasMiss.summary.contains("No annotation found"))
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("canvas_6")).contains(where: { $0.id == "box3" }))

        let wrongDisplayMiss = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id d2_only", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(wrongDisplayMiss.summary.contains("No annotation found"))
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display2).contains(where: { $0.id == "d2_only" }))

        let desktopMissForCanvasItem = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id box1", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(desktopMissForCanvasItem.summary.contains("No annotation found"))
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("canvas_5")).contains(where: { $0.id == "box1" }))

        // 1. Canonical `clear id box1 canvas canvas_5`.
        let cmd1 = try DesktopCommandSyntax.parseCommandLine("clear id box1 canvas canvas_5", pictureBounds: pictureBounds)
        XCTAssertEqual(cmd1.kind, .annotationsClear)
        XCTAssertEqual(cmd1.placement?.id, "box1")
        XCTAssertEqual(cmd1.placement?.canvasID, "canvas_5")
        _ = try await session.executeCommandForTesting(cmd1)
        XCTAssertEqual(
            session.drawingOverlay.allDrawings(for: .canvas("canvas_5")).map(\.id),
            ["box2", "keep_c5"]
        )
        XCTAssertEqual(state.floatingCanvases.count, 2, "Selective canvas clear must never close or wipe the canvas")

        // 2. Alias `canvas canvas_5 clear id box2`.
        let cmd2 = try DesktopCommandSyntax.parseCommandLine("canvas canvas_5 clear id box2", pictureBounds: pictureBounds)
        XCTAssertEqual(cmd2.kind, .annotationsClear)
        XCTAssertEqual(cmd2.placement?.id, "box2")
        XCTAssertEqual(cmd2.placement?.canvasID, "canvas_5")
        _ = try await session.executeCommandForTesting(cmd2)
        XCTAssertEqual(session.drawingOverlay.allDrawings(for: .canvas("canvas_5")).map(\.id), ["keep_c5"])

        // 3. Existing full-canvas clear syntax `canvas clear id canvas_5` stays 100% preserved.
        let fullCanvasClear = try DesktopCommandSyntax.parseCommandLine("canvas clear id canvas_5", pictureBounds: pictureBounds)
        XCTAssertEqual(fullCanvasClear.kind, .canvas)
        XCTAssertEqual(fullCanvasClear.canvasOperation, .clear)
        XCTAssertEqual(fullCanvasClear.placement?.canvasID, "canvas_5")
        _ = try await session.executeCommandForTesting(fullCanvasClear)
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("canvas_5")).isEmpty)
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("canvas_6")).contains(where: { $0.id == "box3" }))
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).contains(where: { $0.id == "desk_box" }))

        // 4. Structured JSON `{"command":"clear","id":"box3","canvas":"canvas_6"}` & desktop JSON `{"command":"clear","id":"desk_box"}`.
        let jsonCanvasClear = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"clear","id":"box3","canvas":"canvas_6"}"#.utf8),
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(jsonCanvasClear.kind, .annotationsClear)
        XCTAssertEqual(jsonCanvasClear.placement?.id, "box3")
        XCTAssertEqual(jsonCanvasClear.placement?.canvasID, "canvas_6")
        _ = try await session.executeCommandForTesting(jsonCanvasClear)
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("canvas_6")).isEmpty)

        let jsonDesktopClear = try DesktopCommandSyntax.parseAppActionJSON(
            Data(#"{"command":"clear","id":"desk_box"}"#.utf8),
            pictureBounds: pictureBounds
        )
        _ = try await session.executeCommandForTesting(jsonDesktopClear)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: display1).isEmpty)
    }

    @MainActor
    func testSelectiveClearMissingIdReturnsDiagnosticWithoutFallingBackToFullClear() async throws {
        let display1: CGDirectDisplayID = 701
        let (state, session, _, cleanup) = try makeSession(displayID: display1)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,240,200 red id keep_shape", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 5 300,300 420,360", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 400,130 id ethan:Ethan", pictureBounds: pictureBounds)
        )

        let miss = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id missing", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(miss.summary.contains("missing"))
        XCTAssertTrue(miss.summary.contains("nothing cleared"))

        // Verify zero fallback to full clear.
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "keep_shape" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1)
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).map(\.text), ["Ethan"])

        // Existing syntax error guard stays intact for unrecognized bare arguments (`clear all`).
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("clear all")) {
            XCTAssertEqual($0 as? DesktopControlError, .clearTakesNoArguments)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("clear id"))
    }

    @MainActor
    func testSelectiveClearPlatterDeletesUnsharedLabelsKeepsSharedLabelsAndLabelClearKeepsPlatter() async throws {
        let display1: CGDirectDisplayID = 701
        let (state, session, _, cleanup) = try makeSession(displayID: display1)
        defer { cleanup() }

        let commands = [
            "platter 500,200,760,380 id platter_a",
            "platter 660,200,920,380 id platter_b",
            "label 520,230 white id lbl_a1 : Delete Single Label",
            "label 520,270 white id lbl_a2 : Unshared Inside A",
            "label 690,240 white id lbl_shared_b : Shared Inside B",
            "ink text1 white 16 520,320 id pill_a:Pill Inside A",
            "ink pen magenta 4 120,500 260,540",
        ]
        for line in commands {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        // Deleting one label must NEVER delete its enclosing platter.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id lbl_a1", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "lbl_a1" }))
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "platter_a" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "lbl_a2" }))

        // Selectively clearing `platter_a` atomically removes `platter_a`, `lbl_a2`, and `pill_a`,
        // while keeping `platter_b`, `lbl_shared_b`, and unrelated desktop `ink` strokes intact.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id platter_a", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(state.glassPlatters.contains(where: { $0.id == "platter_a" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "lbl_a2" }))
        XCTAssertFalse(session.drawingOverlay.drawings(forDisplay: display1).contains(where: { $0.id == "lbl_a2" }))
        XCTAssertFalse(session.inkLayer.texts(forDisplay: display1).contains(where: { $0.name == "pill_a" }))
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "platter_b" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "lbl_shared_b" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1)
    }

    func testSystemPromptDocumentsSelectiveClearInPlaceIdAndPersistentFaceTrackedInkText1() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertTrue(prompt.contains("clear [id NAME [canvas CID]]"))
        XCTAssertTrue(prompt.contains("in-place replacement"))
        XCTAssertTrue(prompt.contains("bare `clear` wipes ALL desktop annotations and freehand `ink` strokes"))
        XCTAssertTrue(prompt.contains("never cover old objects with filled rects"))
        XCTAssertTrue(prompt.contains("[id NAME] [track=face]:TEXT"))
    }

    // MARK: - Part 2: Persistent Named `ink text1` Pills Across Turns (Issue #92A)

    @MainActor
    func testPersistentNamedInkText1SurvivesTurnsSteeringBusyDoubleEscAndDisplayRoundTrips() async throws {
        let display1: CGDirectDisplayID = 701
        let display2: CGDirectDisplayID = 702
        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: screenRect2x)
        let frame2 = try makeDisplayFrame(displayID: display2, screenRect: CGRect(x: 2560, y: 0, width: 1920, height: 1080))
        let frameBox = SCFTLockedBox(frame1)
        let frontmostBox = SCFTLockedBox<(name: String, bundleID: String, pid: pid_t)>(("PhotoApp", "com.example.photo", 5100))
        let (state, session, transport, cleanup) = try makeSession(
            displayID: display1,
            frontmostBox: frontmostBox,
            frameBox: frameBox
        )
        defer { cleanup() }

        // 1. Streaming preview parses `id ethan` & `track=face` cleanly before newline.
        let partial = try XCTUnwrap(
            DesktopCommandSyntax.parsePartialInkText1(
                "ink text1 white 18 400,130 id ethan track=face:Eth",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertEqual(partial.id, "ethan")
        XCTAssertTrue(partial.trackFace)
        XCTAssertEqual(partial.text, "Eth")

        // 2. Place two nearby named persistent pills + one overlapping unnamed `.turnReply` pill.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 400,130 id ethan:Ethan", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 430,132 id michael:Michael", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 410,135:Ephemeral Turn Reply", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen pink 5 700,200 760,240", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Overlap replacement MUST NOT delete `"Ethan"` or `"Michael"`.
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).count, 3)
        let ethanBefore = try XCTUnwrap(session.inkLayer.texts(forDisplay: display1).first(where: { $0.name == "ethan" }))
        XCTAssertEqual(ethanBefore.persistence, .persistent)
        XCTAssertEqual(ethanBefore.ownerPID, 5100)

        // In-place upsert by `(display, ownerPID, name)` reuses canonical UUID without creating duplicates.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 405,128 id ethan:Ethan!", pictureBounds: pictureBounds)
        )
        let ethanAfterUpsert = try XCTUnwrap(session.inkLayer.texts(forDisplay: display1).first(where: { $0.name == "ethan" }))
        XCTAssertEqual(ethanAfterUpsert.id, ethanBefore.id, "Named upsert must reuse canonical UUID in-place")
        XCTAssertEqual(ethanAfterUpsert.text, "Ethan!")
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).filter { $0.name == "ethan" }.count, 1)

        // 3. New turn (`submitTextPrompt` -> `clearDesktopInkTexts()`): clears unnamed pill, preserves named persistent pills!
        session.submitTextPrompt("Draw a flower above Michael's head")
        let sent = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent)

        XCTAssertFalse(
            session.inkLayer.texts(forDisplay: display1).contains(where: { $0.text == "Ephemeral Turn Reply" }),
            "Unnamed turnReply pill must auto-clear on new turn (Issue #16)"
        )
        XCTAssertEqual(
            Set(session.inkLayer.texts(forDisplay: display1).compactMap(\.name)),
            Set(["ethan", "michael"]),
            "Named persistent pills must survive submitPrompt / clearDesktopInkTexts()"
        )

        // 4. Direct steering / speculative `clearDesktopInkTexts()` + busy Double-Escape + task interrupt preserve persistent pills.
        session.clearDesktopInkTexts()
        XCTAssertEqual(Set(session.inkLayer.texts(forDisplay: display1).compactMap(\.name)), Set(["ethan", "michael"]))

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 5000\n"))
        let busy = await waitUntil { await MainActor.run { session.isCommandRunnerActive } }
        XCTAssertTrue(busy)

        XCTAssertEqual(session.handleDoubleEscape(), .interruptedActiveTurn)
        XCTAssertEqual(Set(session.inkLayer.texts(forDisplay: display1).compactMap(\.name)), Set(["ethan", "michael"]))

        // 5. Display 1 -> Display 2 (different frontmost app PID 9999) -> Display 1: `ownerPID` stays pinned to 5100!
        frontmostBox.value = ("OtherApp", "com.example.other", 9999)
        state.activeExternalAppPID = 9999
        frameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        frameBox.value = frame1
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let ethanLabelAfterSwitch = try XCTUnwrap(state.floatingLabels.first(where: { $0.persistentName == "ethan" }))
        XCTAssertEqual(ethanLabelAfterSwitch.attachedAppPID, 5100, "ownerPID must stay pinned across display switches")

        // Switch back to PhotoApp (5100).
        frontmostBox.value = ("PhotoApp", "com.example.photo", 5100)
        state.activeExternalAppPID = 5100

        // 6. Selective `clear id ethan` removes ONLY `"Ethan"` while preserving `"Michael"` and desktop ink strokes.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id ethan", pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).compactMap(\.name), ["michael"])
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1)

        // 7. Manual hover-X close clears `"Michael"`.
        let michaelLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.persistentName == "michael" }))
        _ = state.removeFloatingLabel(id: michaelLabel.id)
        state.onFloatingLabelDismissed?(michaelLabel.id)
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1).isEmpty)

        // 8. Idle Double-Escape clears persistent pills cleanly (PR #129 3-tier semantics).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 400,130 id ethan:Ethan", pictureBounds: pictureBounds)
        )
        state.phase = .listening
        XCTAssertEqual(session.handleDoubleEscape(), .clearedDesktopAnnotations)
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1).isEmpty)

        // 9. Explicit user Clear All (`clearDesktopAnnotationsByUser()`) and normal `stopVoiceSession()` clear persistent pills.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 400,130 id ethan:Ethan", pictureBounds: pictureBounds)
        )
        session.clearDesktopAnnotationsByUser()
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1).isEmpty)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 400,130 id ethan:Ethan", pictureBounds: pictureBounds)
        )
        state.isVoiceActive = true
        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1).isEmpty)
    }

    // MARK: - Part 3: Opt-In 30fps Vision Face Tracking & 0-FPS Dormancy (Issue #92B)

    func testFaceAnchorMatcherPreventsEthanAndMichaelSwapDuringCrossingAndOptimalPermutation() {
        let displayID: CGDirectDisplayID = 701
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )

        // Vision boundingBox uses bottom-left origin: center top-left y = 1 - midY.
        func faceBox(centerX: CGFloat, centerTopLeftY: CGFloat, size: CGFloat) -> DetectedFaceObservation {
            let visionMidY = 1.0 - centerTopLeftY
            return DetectedFaceObservation(
                visionBoundingBox: CGRect(
                    x: centerX - size * 0.5,
                    y: visionMidY - size * 0.5,
                    width: size,
                    height: size
                )
            )
        }

        var states = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "ethan",
                displayID: displayID,
                baseNormPoint: CGPoint(x: 0.30, y: 0.24),
                kind: .drawingLabel("ethan")
            )),
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "michael",
                displayID: displayID,
                baseNormPoint: CGPoint(x: 0.70, y: 0.24),
                kind: .drawingLabel("michael")
            )),
        ]

        // Ethan (closer, area 0.24^2) walks right from 0.30 -> 0.56 while Michael (further, area 0.16^2) walks left 0.70 -> 0.44.
        let steps: [(t: TimeInterval, ethanX: CGFloat, michaelX: CGFloat)] = [
            (0.000, 0.30, 0.70),
            (0.033, 0.36, 0.64),
            (0.066, 0.42, 0.58),
            (0.100, 0.48, 0.52),
            (0.133, 0.54, 0.46), // Crossing point! Velocity + area + optimal assignment must NOT swap!
            (0.166, 0.60, 0.40),
        ]

        var latestOffsets: [String: CGSize] = [:]
        for step in steps {
            // Deliberately pass faces in reversed order on crossing frames to prove order-independence.
            let faces = step.t >= 0.100
                ? [faceBox(centerX: step.michaelX, centerTopLeftY: 0.40, size: 0.16),
                   faceBox(centerX: step.ethanX, centerTopLeftY: 0.40, size: 0.24)]
                : [faceBox(centerX: step.ethanX, centerTopLeftY: 0.40, size: 0.24),
                   faceBox(centerX: step.michaelX, centerTopLeftY: 0.40, size: 0.16)]
            latestOffsets = FaceAnchorMatcher.step(
                states: &states,
                faces: faces,
                streamDisplayID: displayID,
                geometry: geom,
                at: step.t
            )
        }

        XCTAssertEqual(states[0].lockedFaceCenter?.x ?? 0, 0.60, accuracy: 0.001, "Ethan must stay locked to right-moving face (no swap)")
        XCTAssertEqual(states[1].lockedFaceCenter?.x ?? 0, 0.40, accuracy: 0.001, "Michael must stay locked to left-moving face (no swap)")
        XCTAssertGreaterThan(latestOffsets["ethan"]?.width ?? 0, 120.0, "Ethan pill offset must move strongly right")
        XCTAssertLessThan(latestOffsets["michael"]?.width ?? 0, -120.0, "Michael pill offset must move strongly left")

        // Verify exact optimal permutation beats greedy assignment on classic greedy trap:
        // Anchor A locked at 0.40, Anchor B locked at 0.46; Faces at 0.44 and 0.60.
        // Greedy would assign B->0.44 (0.02) and A->0.60 (0.20, sum 0.22); optimal assigns A->0.44 (0.04) and B->0.60 (0.14, sum 0.18).
        var trapA = FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
            anchorID: "a", displayID: displayID, baseNormPoint: CGPoint(x: 0.40, y: 0.30), kind: .drawingLabel("a")
        ))
        trapA.lockedFaceCenter = CGPoint(x: 0.40, y: 0.40)
        trapA.lockedFaceArea = 0.04
        trapA.lastMatchedAt = 1.0
        var trapB = FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
            anchorID: "b", displayID: displayID, baseNormPoint: CGPoint(x: 0.46, y: 0.30), kind: .drawingLabel("b")
        ))
        trapB.lockedFaceCenter = CGPoint(x: 0.46, y: 0.40)
        trapB.lockedFaceArea = 0.04
        trapB.lastMatchedAt = 1.0

        let trapFaces = [
            faceBox(centerX: 0.44, centerTopLeftY: 0.40, size: 0.20),
            faceBox(centerX: 0.60, centerTopLeftY: 0.40, size: 0.20),
        ]
        let assignment = FaceAnchorMatcher.optimalAssign(anchors: [trapA, trapB], faces: trapFaces, at: 1.033)
        XCTAssertEqual(assignment[0], 0, "Optimal assignment must map Anchor A -> Face 0 (total cost 0.18 < greedy 0.22)")
        XCTAssertEqual(assignment[1], 1, "Optimal assignment must map Anchor B -> Face 1")

        // Gating threshold (0.22): face jump of 0.35 must be rejected.
        let farFace = [faceBox(centerX: 0.85, centerTopLeftY: 0.40, size: 0.20)]
        let gatedOut = FaceAnchorMatcher.optimalAssign(anchors: [trapA], faces: farFace, at: 1.033)
        XCTAssertTrue(gatedOut.isEmpty, "Face beyond 0.22 gating threshold must be rejected")
    }

    func testFaceAnchorTrackerEMASmoothingDeadbandOcclusionHoldAnd4FPSProbeBackoff() throws {
        let displayID: CGDirectDisplayID = 701
        // Non-1.0 ptScale = 2.0 (1280x720 picture -> 2560x1440 screen).
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )

        let nowBox = SCFTLockedBox<TimeInterval>(10.0)
        let detectorQueue = SCFTLockedBox<[DetectedFaceObservation]>([])
        let detectorCalls = SCFTLockedBox<Int>(0)
        let tracker = FaceAnchorTracker(
            faceDetector: { _ in
                detectorCalls.mutate { $0 += 1 }
                return detectorQueue.value
            },
            streamControl: { _, _, _, _ in },
            nowProvider: { nowBox.value }
        )

        let anchor = FaceTrackedAnchorDescriptor(
            anchorID: "ethan",
            displayID: displayID,
            baseNormPoint: CGPoint(x: 0.50, y: 0.25),
            kind: .drawingLabel("ethan")
        )
        tracker.reconcileAnchors([anchor], geometry: geom)

        func faceAt(cx: CGFloat, cy: CGFloat = 0.40) -> DetectedFaceObservation {
            DetectedFaceObservation(
                visionBoundingBox: CGRect(x: cx - 0.10, y: (1.0 - cy) - 0.10, width: 0.20, height: 0.20)
            )
        }

        // Initial lock at cx=0.50 -> offset remains .zero.
        let lockOffsets = tracker.processDetectedFaces([faceAt(cx: 0.50)], displayID: displayID, geometry: geom, at: 10.0)
        XCTAssertEqual(lockOffsets["ethan"], .zero)

        // Sub-deadband micro-jitter (+0.0004 * 2560 = +1.024pt; EMA = 0.39pt < 1.5pt) -> stays .zero.
        let jitterOffsets = tracker.processDetectedFaces([faceAt(cx: 0.5004)], displayID: displayID, geometry: geom, at: 10.033)
        XCTAssertEqual(jitterOffsets["ethan"], .zero, "Sub-1.5pt jitter must be absorbed by deadband")

        // Real step (+0.05 * 2560 = +128pt raw; EMA alpha=0.38 -> ~48.6pt).
        let movedOffsets = tracker.processDetectedFaces([faceAt(cx: 0.55)], displayID: displayID, geometry: geom, at: 10.066)
        XCTAssertEqual(movedOffsets["ethan"]?.width ?? 0, 128.0 * 0.38, accuracy: 1.0, "EMA alpha=0.38 must damp step cleanly")

        // Brief occlusion (< 1.5s): empty face list holds last published offset cleanly without jumping to zero.
        let heldOffset = tracker.processDetectedFaces([], displayID: displayID, geometry: geom, at: 11.0)
        XCTAssertEqual(heldOffset["ethan"], movedOffsets["ethan"], "Brief occlusion (< 1.5s) must hold last published offset")
        XCTAssertFalse(tracker.isInProbeBackoffMode)

        // After >= 3.0s unfound (t = 14.1, since unfound at 11.0): enters 4fps probe backoff.
        let stillHeld = tracker.processDetectedFaces([], displayID: displayID, geometry: geom, at: 14.1)
        XCTAssertEqual(stillHeld["ethan"], movedOffsets["ethan"])
        XCTAssertTrue(tracker.isInProbeBackoffMode, "Tracker must drop to 4fps probe mode after >= 3.0s unfound")

        // Verify 4fps probe throttling on incoming CVPixelBuffers (0.25s min interval).
        let pb = try makeSyntheticPixelBuffer()
        detectorQueue.value = []
        let callsBefore = detectorCalls.value
        nowBox.value = 14.20
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 14.20)
        // Wait for single-flight async Vision dispatch to finish.
        let exp1 = expectation(description: "first probe frame processed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { exp1.fulfill() }
        wait(for: [exp1], timeout: 1.0)
        XCTAssertEqual(detectorCalls.value, callsBefore + 1)

        // Arriving 0.05s later (< 0.25s) must be skipped under 4fps probe backoff.
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 14.25)
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 14.35)
        let exp2 = expectation(description: "throttled probe frames skipped")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { exp2.fulfill() }
        wait(for: [exp2], timeout: 1.0)
        XCTAssertEqual(detectorCalls.value, callsBefore + 1, "Intermediate frames within 0.25s must be throttled at 4fps")

        // Arriving at +0.26s (>= 0.25s) runs probe and re-acquiring a face immediately exits probe backoff.
        detectorQueue.value = [faceAt(cx: 0.55)]
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 14.46)
        let exp3 = expectation(description: "reacquired face exits probe mode")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { exp3.fulfill() }
        wait(for: [exp3], timeout: 1.0)
        XCTAssertEqual(detectorCalls.value, callsBefore + 2)
        XCTAssertFalse(tracker.isInProbeBackoffMode, "Re-acquiring face must immediately exit 4fps probe mode")
    }

    @MainActor
    func testFaceAnchorTrackerMultiDisplayIsolationZeroAppStateFanoutAndStrictZeroFPSDormancy() async throws {
        let display1: CGDirectDisplayID = 701
        let display2: CGDirectDisplayID = 702
        let geom1 = DisplayGeometry(
            displayID: display1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )
        let geom2 = DisplayGeometry(
            displayID: display2,
            originX: 1280,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )

        // 1. Multi-display isolation: Display 1 Vision frame must NEVER mutate Display 2's anchor!
        var multiStates = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "d1_pill", displayID: display1, baseNormPoint: CGPoint(x: 0.30, y: 0.25), kind: .drawingLabel("d1_pill")
            )),
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "d2_pill", displayID: display2, baseNormPoint: CGPoint(x: 0.30, y: 0.25), kind: .drawingLabel("d2_pill")
            )),
        ]
        let f0 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.20, y: 0.50, width: 0.20, height: 0.20))
        let f1 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.30, y: 0.50, width: 0.20, height: 0.20))
        _ = FaceAnchorMatcher.step(states: &multiStates, faces: [f0], streamDisplayID: display1, geometry: geom1, at: 1.0)
        let afterD1Move = FaceAnchorMatcher.step(states: &multiStates, faces: [f1], streamDisplayID: display1, geometry: geom1, at: 1.033)
        XCTAssertGreaterThan(afterD1Move["d1_pill"]?.width ?? 0, 20.0, "Display 1 anchor must update using Display 1 geometry")
        XCTAssertEqual(afterD1Move["d2_pill"], .zero, "Display 2 anchor must NEVER be modified by a Display 1 stream frame")
        _ = geom2

        // 2. End-to-end DesktopSession dormancy + host-app hide + 0 AppState.objectWillChange at 30Hz.
        struct StreamTransitionRecord: Equatable {
            let enabled: Bool
            let fps: Int
            let displayID: CGDirectDisplayID?
        }
        let transitions = SCFTLockedBox<[StreamTransitionRecord]>([])
        let nowBox = SCFTLockedBox<TimeInterval>(50.0)
        let tracker = FaceAnchorTracker(
            faceDetector: { _ in [f1] },
            streamControl: { enabled, fps, dispID, _ in
                transitions.mutate { $0.append(StreamTransitionRecord(enabled: enabled, fps: fps, displayID: dispID)) }
            },
            nowProvider: { nowBox.value }
        )

        let frontmostBox = SCFTLockedBox<(name: String, bundleID: String, pid: pid_t)>(("PhotoApp", "com.example.photo", 5100))
        let frame1 = try makeDisplayFrame(displayID: display1, screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let (state, session, _, cleanup) = try makeSession(
            displayID: display1,
            screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720),
            frontmostBox: frontmostBox,
            frameBox: SCFTLockedBox(frame1),
            faceAnchorTracker: tracker
        )
        defer { cleanup() }

        // Starts strictly dormant (0-FPS).
        XCTAssertFalse(tracker.isTrackingActive)
        XCTAssertEqual(tracker.targetStreamFPS, 0)
        XCTAssertTrue(transitions.value.isEmpty)

        // Add tracked named pill -> activates 30fps on Display 1.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 384,180 id ethan track=face:Ethan", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(tracker.isTrackingActive)
        XCTAssertEqual(tracker.targetStreamFPS, 30)
        XCTAssertEqual(transitions.value.last, StreamTransitionRecord(enabled: true, fps: 30, displayID: display1))

        // Verify 30Hz hot-path offset updates emit ZERO top-level AppState.objectWillChange broadcasts!
        var appStateBroadcasts = 0
        let appStateCancellable = state.objectWillChange.sink { _ in appStateBroadcasts += 1 }
        defer { appStateCancellable.cancel() }

        var leafBroadcasts = 0
        let leafCancellable = state.faceTrackingModel.objectWillChange.sink { _ in leafBroadcasts += 1 }
        defer { leafCancellable.cancel() }

        let ethanLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.persistentName == "ethan" }))
        let ethanAnchorID = try XCTUnwrap(ethanLabel.resolvedFaceAnchorID)
        _ = tracker.processDetectedFaces([f0], displayID: display1, geometry: geom1, at: 50.00)
        _ = tracker.processDetectedFaces([f1], displayID: display1, geometry: geom1, at: 50.033)
        let offsetApplied = await waitUntil {
            await MainActor.run { (state.faceTrackingOffsets[ethanAnchorID]?.width ?? 0) > 20.0 }
        }
        XCTAssertTrue(offsetApplied)
        XCTAssertEqual(appStateBroadcasts, 0, "30Hz face tracking hot path must emit ZERO top-level AppState.objectWillChange")
        XCTAssertGreaterThanOrEqual(leafBroadcasts, 1, "Leaf FaceTrackingOffsetModel should publish offset updates")

        // Host app hidden / switched away (pid 5100 -> pid 9999) -> IMMEDIATE 0-FPS dormancy!
        state.activeExternalAppPID = 9999
        XCTAssertFalse(tracker.isTrackingActive, "Hiding/switching away from host app must drop face tracking to 0-FPS")
        XCTAssertEqual(tracker.targetStreamFPS, 0)
        XCTAssertEqual(transitions.value.last, StreamTransitionRecord(enabled: false, fps: 15, displayID: nil))
        XCTAssertTrue(state.faceTrackingOffsets.isEmpty)

        // Switching back to host app (pid 5100) auto-resumes 30fps!
        state.activeExternalAppPID = 5100
        XCTAssertTrue(tracker.isTrackingActive)
        XCTAssertEqual(transitions.value.last, StreamTransitionRecord(enabled: true, fps: 30, displayID: display1))

        // Removing the last tracked anchor via `clear id ethan` -> IMMEDIATE 0-FPS dormancy!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id ethan", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(tracker.isTrackingActive)
        XCTAssertEqual(tracker.targetStreamFPS, 0)
        XCTAssertEqual(transitions.value.last, StreamTransitionRecord(enabled: false, fps: 15, displayID: nil))
        XCTAssertTrue(state.faceTrackingOffsets.isEmpty)

        // Re-add tracked anchor and verify `shutdown()` immediately restores 0-FPS dormancy.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 400,180 white id head_lbl track=face : Head", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(tracker.isTrackingActive)
        session.shutdown()
        XCTAssertFalse(tracker.isTrackingActive)
        XCTAssertEqual(transitions.value.last, StreamTransitionRecord(enabled: false, fps: 15, displayID: nil))
    }

    func testScreenCaptureManagerThrottlesThumbnailsToAtMost15FPSDuring30FPSFaceTracking() async throws {
        let overlays = CaptureVisibleOverlayWindowRegistry()
        let mockStream = SCFTMockCaptureStream()
        let manager = ScreenCaptureManager(overlays: overlays) { _ in
            ScreenCaptureManager.StartedStream(
                source: mockStream,
                pixelWidth: 1280,
                overlays: overlays.snapshot
            )
        }
        defer { manager.stopStream() }

        await manager.requestStream(for: 101)?.value

        let liveCallbackCount = SCFTLockedBox<Int>(0)
        let seenDisplayIDs = SCFTLockedBox<Set<CGDirectDisplayID>>([])
        manager.setLiveFrameTracking(enabled: true, fps: 30, targetDisplayID: 101) { _, dispID, _ in
            liveCallbackCount.mutate { $0 += 1 }
            seenDisplayIDs.mutate { $0.insert(dispID) }
        }

        XCTAssertEqual(manager.currentDesiredFrameRate, 30)
        XCTAssertTrue(manager.hasLiveFrameListener)

        let pb = try makeSyntheticPixelBuffer()
        var thumbnailExtractorCalls = 0
        let startTime: CFAbsoluteTime = 1_000.0
        // Feed 30 frames over 1.0 second (exact 30fps, dt = 33.33ms).
        for frameIdx in 0..<30 {
            let t = startTime + (Double(frameIdx) / 30.0)
            manager.ingestLivePixelBuffer(
                pb,
                fromStream: mockStream,
                at: t,
                nowMonotonic: t,
                thumbnailExtractor: { _ in
                    thumbnailExtractorCalls += 1
                    return [UInt8](repeating: UInt8(frameIdx), count: 640)
                }
            )
        }

        XCTAssertEqual(liveCallbackCount.value, 30, "Vision listener must receive full 30fps frame stream")
        XCTAssertEqual(seenDisplayIDs.value, Set([101]), "Vision listener must receive exact streamDisplayID")
        XCTAssertLessThanOrEqual(
            thumbnailExtractorCalls,
            15,
            "makeLumaThumbnail must be throttled to <= 15fps during 30fps face tracking so downstream wait/watchdog never double-count"
        )
        XCTAssertGreaterThanOrEqual(thumbnailExtractorCalls, 14, "Throttled thumbnail rate should stay near nominal 15fps")
        XCTAssertEqual(
            Int(manager.currentThumbnailSequenceForTesting),
            thumbnailExtractorCalls,
            "thumbnailBuffer.sequence must strictly match throttled <=15fps count"
        )

        // Disable face tracking -> strictly restores 15fps and detaches listener (0-FPS Vision dormancy).
        manager.setLiveFrameTracking(enabled: false)
        XCTAssertEqual(manager.currentDesiredFrameRate, ScreenCaptureManager.defaultStreamFrameRate)
        XCTAssertFalse(manager.hasLiveFrameListener)

        let callbacksBeforeDormant = liveCallbackCount.value
        manager.ingestLivePixelBuffer(
            pb,
            fromStream: mockStream,
            at: startTime + 2.0,
            nowMonotonic: startTime + 2.0,
            thumbnailExtractor: { _ in [UInt8](repeating: 1, count: 640) }
        )
        XCTAssertEqual(liveCallbackCount.value, callbacksBeforeDormant, "Detached Vision callback must receive zero frames when dormant")
    }

    @MainActor
    func testLazy2HzCanonicalSyncSeamlessRebaseSingleFlightDropAndCanvasNamedInkClear() async throws {
        let displayID: CGDirectDisplayID = 701
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )

        // 1. Single-flight drop-stale-frame: concurrent frames while Vision detector is busy are dropped cleanly.
        let gate = DispatchSemaphore(value: 0)
        let enteredDetector = DispatchSemaphore(value: 0)
        let nowBox = SCFTLockedBox<TimeInterval>(100.0)
        let singleFlightTracker = FaceAnchorTracker(
            faceDetector: { _ in
                enteredDetector.signal()
                _ = gate.wait(timeout: .now() + 1.0)
                return []
            },
            streamControl: { _, _, _, _ in },
            nowProvider: { nowBox.value }
        )
        singleFlightTracker.reconcileAnchors([
            FaceTrackedAnchorDescriptor(
                anchorID: "sf_anchor",
                displayID: displayID,
                baseNormPoint: CGPoint(x: 0.40, y: 0.25),
                kind: .drawingLabel("sf_anchor")
            )
        ], geometry: geom)

        let pb = try makeSyntheticPixelBuffer()
        singleFlightTracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 100.00)
        XCTAssertEqual(enteredDetector.wait(timeout: .now() + 1.0), .success)
        singleFlightTracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 100.033)
        singleFlightTracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 100.066)
        gate.signal()
        let sfDone = await waitUntil { singleFlightTracker.processedVisionFrameCount == 1 }
        XCTAssertTrue(sfDone)
        XCTAssertEqual(singleFlightTracker.droppedStaleFrameCount, 2, "Stale frames arriving while Vision is busy must be dropped single-flight")
        singleFlightTracker.stop()

        // 2. Lazy ~2Hz canonical sync: 14 consecutive 30fps frames (< 0.5s) emit ZERO canonical syncs,
        //    and >= 0.5s triggers lazy canonical sync rebasing canonical InkText anchor seamlessly!
        let syncClock = SCFTLockedBox<TimeInterval>(200.0)
        let tracker = FaceAnchorTracker(
            faceDetector: { _ in [] },
            streamControl: { _, _, _, _ in },
            nowProvider: { syncClock.value }
        )
        let frame1 = try makeDisplayFrame(displayID: displayID, screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let (state, session, _, cleanup) = try makeSession(
            displayID: displayID,
            screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720),
            frameBox: SCFTLockedBox(frame1),
            faceAnchorTracker: tracker
        )
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 384,180 id ethan track=face:Ethan", pictureBounds: pictureBounds)
        )
        let initialAnchorX = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.name == "ethan" })?.anchor.x)
        XCTAssertEqual(initialAnchorX, 384.0, accuracy: 0.5)

        let f0 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.20, y: 0.50, width: 0.20, height: 0.20))
        let fMoved = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.30, y: 0.50, width: 0.20, height: 0.20))
        _ = tracker.processDetectedFaces([f0], displayID: displayID, geometry: geom, at: 200.00)

        // 14 frames at 30fps (200.033 .. 200.466, all < 0.5s since 200.00): canonical InkText anchor stays untouched (no 30Hz sync)!
        for i in 1...14 {
            let t = 200.0 + Double(i) / 30.0
            syncClock.value = t
            _ = tracker.processDetectedFaces([fMoved], displayID: displayID, geometry: geom, at: t)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        let midAnchorX = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.name == "ethan" })?.anchor.x)
        XCTAssertEqual(midAnchorX, 384.0, accuracy: 0.5, "Canonical anchor must NOT sync at 30Hz during < 0.5s hot-path updates")

        // At t = 200.55 (>= 0.5s): lazy ~2Hz canonical sync fires, updating canonical anchor and rebasing offset toward zero!
        syncClock.value = 200.55
        _ = tracker.processDetectedFaces([fMoved], displayID: displayID, geometry: geom, at: 200.55)
        let rebased = await waitUntil {
            await MainActor.run {
                let updatedX = session.inkLayer.texts(forDisplay: displayID).first(where: { $0.name == "ethan" })?.anchor.x ?? 0
                return updatedX > 480.0
            }
        }
        XCTAssertTrue(rebased, "Lazy ~2Hz canonical sync must rebase canonical InkText anchor once >= 0.5s elapses")
        let ethanLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.persistentName == "ethan" }))
        let residualOffset = state.faceTrackingOffsets[ethanLabel.id] ?? .zero
        XCTAssertEqual(residualOffset.width, 0.0, accuracy: 1.0, "Rebased screen-point offset must reset seamlessly to ~0")

        // 3. Canvas-scoped named `ink text1` selective clear stays isolated from desktop `ink`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id canvas_5 title "Board" 40,40,360,260"#, pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 100,100 id note1:Canvas Note", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id note1", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(
            session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "note1" && $0.targetCanvasID == "canvas_5" }),
            "Desktop `clear id note1` must never delete canvas-scoped named pill"
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id note1 canvas canvas_5", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "note1" }))
        XCTAssertTrue(session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "ethan" }), "Desktop pill survives canvas selective clear")
    }

    // MARK: - Round-1 Review Regressions (P1 #1..#5, Grok #7, Gemini #8 & P2 Geometry/Occlusion)

    func testCrossDisplayDuplicateAnchorIDDoesNotCrashAndTwoFaceDisplayIsolationHolds() {
        let display1: CGDirectDisplayID = 701
        let display2: CGDirectDisplayID = 702
        let geom1 = DisplayGeometry(
            displayID: display1, originX: 0, originY: 0,
            screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0
        )
        let geom2 = DisplayGeometry(
            displayID: display2, originX: 1280, originY: 0,
            screenWidth: 2560, screenHeight: 1440, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0
        )
        let tracker = FaceAnchorTracker(
            faceDetector: { _ in [] },
            streamControl: { _, _, _, _ in },
            nowProvider: { 10.0 }
        )
        tracker.updateDisplayGeometry(geom1)
        tracker.updateDisplayGeometry(geom2)

        // Two displays both submit anchors with identical IDs (`ring`, `tag`) plus a duplicate descriptor:
        // must never fatal-error in `Dictionary(uniqueKeysWithValues:)`.
        let descriptors: [FaceTrackedAnchorDescriptor] = [
            FaceTrackedAnchorDescriptor(anchorID: "ring", displayID: display1, baseNormPoint: CGPoint(x: 0.25, y: 0.25), kind: .drawingShape("ring")),
            FaceTrackedAnchorDescriptor(anchorID: "tag", displayID: display1, baseNormPoint: CGPoint(x: 0.75, y: 0.25), kind: .drawingLabel("tag")),
            FaceTrackedAnchorDescriptor(anchorID: "ring", displayID: display2, baseNormPoint: CGPoint(x: 0.25, y: 0.25), kind: .drawingShape("ring")),
            FaceTrackedAnchorDescriptor(anchorID: "tag", displayID: display2, baseNormPoint: CGPoint(x: 0.75, y: 0.25), kind: .drawingLabel("tag")),
            FaceTrackedAnchorDescriptor(anchorID: "ring", displayID: display2, baseNormPoint: CGPoint(x: 0.26, y: 0.25), kind: .drawingShape("ring")),
        ]
        tracker.reconcileAnchors(descriptors, geometry: geom1)
        XCTAssertEqual(tracker.activeAnchorCount, 4, "Composite key preserves all 4 cross-display anchors and deduplicates identical descriptor")

        let d1FaceL0 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.15, y: 0.50, width: 0.20, height: 0.20))
        let d1FaceR0 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.65, y: 0.50, width: 0.20, height: 0.20))
        let d1FaceL1 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.23, y: 0.50, width: 0.20, height: 0.20))
        let d1FaceR1 = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.57, y: 0.50, width: 0.20, height: 0.20))

        _ = tracker.processDetectedFaces([d1FaceL0, d1FaceR0], displayID: display1, geometry: geom1, at: 10.0)
        _ = tracker.processDetectedFaces([d1FaceL1, d1FaceR1], displayID: display1, geometry: geom1, at: 10.033)

        let states = tracker.currentTrackStates()
        let d1Ring = states.first(where: { $0.displayID == display1 && $0.anchorID == "ring" })
        let d1Tag = states.first(where: { $0.displayID == display1 && $0.anchorID == "tag" })
        let d2Ring = states.first(where: { $0.displayID == display2 && $0.anchorID == "ring" })
        let d2Tag = states.first(where: { $0.displayID == display2 && $0.anchorID == "tag" })

        XCTAssertGreaterThan(d1Ring?.publishedOffset.width ?? 0, 20.0, "Display 1 ring must track Display 1 left face")
        XCTAssertLessThan(d1Tag?.publishedOffset.width ?? 0, -20.0, "Display 1 tag must track Display 1 right face")
        XCTAssertEqual(d2Ring?.publishedOffset, .zero, "Display 2 ring must remain untouched by Display 1 frames")
        XCTAssertEqual(d2Tag?.publishedOffset, .zero, "Display 2 tag must remain untouched by Display 1 frames")
        XCTAssertEqual(tracker.currentOffsets()["ring"], d1Ring?.publishedOffset)
    }

    func testCrossEpochStaleVisionCallbackIgnoredAcrossStopAndRestart() async throws {
        let displayID: CGDirectDisplayID = 701
        let geom = DisplayGeometry(
            displayID: displayID, originX: 0, originY: 0,
            screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0
        )

        let callNumber = SCFTLockedBox<Int>(0)
        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let faceStaleA = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.35, y: 0.50, width: 0.20, height: 0.20))
        let faceFreshB = DetectedFaceObservation(visionBoundingBox: CGRect(x: 0.20, y: 0.50, width: 0.20, height: 0.20))

        let tracker = FaceAnchorTracker(
            faceDetector: { _ in
                let idx = callNumber.mutate { val -> Int in
                    val += 1
                    return val
                }
                if idx == 1 {
                    enteredA.signal()
                    _ = releaseA.wait(timeout: .now() + 2.0)
                    return [faceStaleA]
                }
                return [faceFreshB]
            },
            streamControl: { _, _, _, _ in },
            nowProvider: { 20.0 }
        )

        let anchor = FaceTrackedAnchorDescriptor(
            anchorID: "ethan",
            displayID: displayID,
            baseNormPoint: CGPoint(x: 0.30, y: 0.25),
            kind: .drawingLabel("ethan")
        )
        tracker.reconcileAnchors([anchor], geometry: geom)
        _ = tracker.processDetectedFaces([faceFreshB], displayID: displayID, geometry: geom, at: 20.0)

        let pb = try makeSyntheticPixelBuffer()
        // Dispatch Vision request A under epoch 1 and pause it mid-flight.
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 20.033)
        XCTAssertEqual(enteredA.wait(timeout: .now() + 1.0), .success)

        // Stop -> restart into a fresh epoch while A is still physically running inside `detector`:
        // incoming frame must be dropped single-flight rather than stacking `visionQueue`.
        tracker.stop()
        tracker.reconcileAnchors([anchor], geometry: geom)
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 20.066)
        XCTAssertEqual(tracker.droppedStaleFrameCount, 1, "Physical in-flight Vision work must prevent stacked queue runs across stop/restart")

        // Release stale request A: its stale `faceStaleA` result must be ignored and physical slot released.
        releaseA.signal()
        let aFinished = await waitUntil { tracker.processedVisionFrameCount == 1 }
        XCTAssertTrue(aFinished)

        // Dispatch fresh epoch-2 frame B now that physical slot is free: applies `faceFreshB` cleanly.
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 20.100)
        let bothProcessed = await waitUntil { tracker.processedVisionFrameCount == 2 }
        XCTAssertTrue(bothProcessed)

        let finalState = try XCTUnwrap(tracker.currentTrackStates().first)
        XCTAssertEqual(finalState.lockedFaceCenter?.x ?? 0, 0.30, accuracy: 0.001, "Stale epoch-1 Vision result must never overwrite epoch-2 state")
        XCTAssertEqual(finalState.publishedOffset, .zero)
    }

    func testRapidAnchorChurnAndStopNeverStacksVisionRunsOrInvokesDetectorAfterStop() async throws {
        let displayID: CGDirectDisplayID = 701
        let geom = DisplayGeometry(
            displayID: displayID, originX: 0, originY: 0,
            screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0
        )

        let invocations = SCFTLockedBox<Int>(0)
        let enteredFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)

        let tracker = FaceAnchorTracker(
            faceDetector: { _ in
                let count = invocations.mutate { val -> Int in
                    val += 1
                    return val
                }
                if count == 1 {
                    enteredFirst.signal()
                    _ = releaseFirst.wait(timeout: .now() + 2.0)
                }
                return []
            },
            streamControl: { _, _, _, _ in },
            nowProvider: { 30.0 }
        )

        let anchor1 = FaceTrackedAnchorDescriptor(
            anchorID: "a1", displayID: displayID, baseNormPoint: CGPoint(x: 0.3, y: 0.3), kind: .drawingLabel("a1")
        )
        let anchor2 = FaceTrackedAnchorDescriptor(
            anchorID: "a2", displayID: displayID, baseNormPoint: CGPoint(x: 0.6, y: 0.3), kind: .drawingLabel("a2")
        )
        tracker.reconcileAnchors([anchor1], geometry: geom)

        let pb = try makeSyntheticPixelBuffer()
        tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 30.0)
        XCTAssertEqual(enteredFirst.wait(timeout: .now() + 1.0), .success)

        // Rapid anchor add/remove churn while physical Vision run 1 is busy must drop frames without stacking.
        for i in 1...4 {
            tracker.reconcileAnchors(i % 2 == 0 ? [anchor1] : [anchor1, anchor2], geometry: geom)
            tracker.processIncomingPixelBuffer(pb, displayID: displayID, at: 30.0 + Double(i) * 0.033)
        }
        XCTAssertEqual(tracker.droppedStaleFrameCount, 4, "Rapid anchor churn while Vision is physically busy must never stack queued runs")

        // Stop tracker and release run 1: no additional detector invocations may occur after stop.
        tracker.stop()
        releaseFirst.signal()
        let firstDone = await waitUntil { tracker.processedVisionFrameCount == 1 }
        XCTAssertTrue(firstDone)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(invocations.value, 1, "No queued Vision detector work may execute after stop()")
    }

    @MainActor
    func testCrossPIDNamedInkCreationPreservesOtherAppsHiddenTrackedDrawingAndNonCreationInkNeverReplaces() async throws {
        let displayID: CGDirectDisplayID = 701
        let frontmostBox = SCFTLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 5100))
        let (state, session, _, cleanup) = try makeSession(displayID: displayID, frontmostBox: frontmostBox)
        defer { cleanup() }

        // App A (pid 5100) creates a tracked desktop drawing `id ethan`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 400,130 white id ethan track=face : AppA Ethan", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "ethan" && $0.ownerPID == 5100 }))

        // Switch to App B (pid 9999) and create a named pill `id ethan`: must NOT delete App A's hidden tracked drawing!
        frontmostBox.value = ("AppB", "com.example.appb", 9999)
        state.activeExternalAppPID = 9999
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 420,160 id ethan:AppB Ethan", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(
            session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "ethan" && $0.ownerPID == 5100 }),
            "App B creating `ink text1 ... id ethan` must NEVER delete App A's hidden tracked drawing"
        )
        XCTAssertTrue(session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "ethan" && $0.ownerPID == 9999 }))

        // Non-creation ink gesture (`ink pen move` / `ink pen up`) with same ID must NEVER replace an existing same-PID drawing!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,220,180 red id pen_target", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen down cyan 4 300,300", pictureBounds: pictureBounds)
        )
        let nonCreationUp = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(
                tool: .pen,
                gesture: .up,
                points: [SkydiveAppEvent.Point(x: 340, y: 340)],
                id: "pen_target"
            )
        )
        _ = try await session.executeCommandForTesting(nonCreationUp)
        XCTAssertTrue(
            session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "pen_target" }),
            "Non-creation ink gesture (`.up`) must never replace an existing desktop drawing"
        )
    }

    @MainActor
    func testDisplayBoundHoverDismissalAcrossDisplaySwitchNeverDeletesDisplayBSameIDItem() async throws {
        let displayA: CGDirectDisplayID = 701
        let displayB: CGDirectDisplayID = 702
        let screenA = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let screenB = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let frameA = try makeDisplayFrame(displayID: displayA, screenRect: screenA)
        let frameB = try makeDisplayFrame(displayID: displayB, screenRect: screenB)
        let frameBox = SCFTLockedBox(frameA)
        let (state, session, _, cleanup) = try makeSession(
            displayID: displayA,
            screenRect: screenA,
            frameBox: frameBox
        )
        defer { cleanup() }

        let panel = DesktopCanvasPanelController(state: state)
        panel.show()
        defer { panel.hide() }

        // Place identically named `shared_tag` on Display A and Display B.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 400,180 white id shared_tag : Display A Tag", pictureBounds: pictureBounds)
        )
        frameBox.value = frameB
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 400,180 white id shared_tag : Display B Tag", pictureBounds: pictureBounds)
        )

        // Return to Display A and hover Display A's `shared_tag` (bound to `displayA`).
        frameBox.value = frameA
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        panel.setInkCloseTargetForTesting(
            .label(id: "shared_tag", bounds: CGRect(x: 400, y: 180, width: 120, height: 30)),
            displayID: displayA
        )
        XCTAssertNotNil(panel.activeInkCloseTargetForTesting)

        // Switch to Display B (which ALSO has `shared_tag`!): Display A's hover target must invalidate
        // AND a late default production `dismiss(oldTarget)` (with targetDisplayID reset to 0, no manual displayID)
        // must NEVER fall back to Display B or delete Display B's `shared_tag`!
        let oldDisplayATarget = InkCloseTarget.label(id: "shared_tag", bounds: CGRect(x: 400, y: 180, width: 120, height: 30))
        frameBox.value = frameB
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        panel.syncInkCloseMonitorForTesting()
        XCTAssertNil(panel.activeInkCloseTargetForTesting, "Display switch must invalidate Display A's hover target even when Display B has same-named item")

        panel.dismissInkCloseTargetForTesting(oldDisplayATarget)
        XCTAssertTrue(
            session.drawingOverlay.drawings(forDisplay: displayB).contains(where: { $0.id == "shared_tag" }),
            "Late production dismiss(oldTarget) after targetDisplayID reset to 0 must NEVER fall back to Display B"
        )
        XCTAssertTrue(state.visibleDesktopLabels.contains(where: { $0.id == "shared_tag" && $0.displayID == displayB }))

        // Also verify even when `model.target` is still bound to Display A (or unset displayID 0) on Display B,
        // default `dismiss(oldDisplayATarget)` refuses to touch Display B's `shared_tag`.
        panel.setInkCloseTargetForTesting(oldDisplayATarget, displayID: displayA)
        panel.dismissInkCloseTargetForTesting(oldDisplayATarget)
        panel.setInkCloseTargetForTesting(oldDisplayATarget, displayID: 0)
        panel.dismissInkCloseTargetForTesting(oldDisplayATarget)
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayB).contains(where: { $0.id == "shared_tag" }))
        XCTAssertTrue(state.visibleDesktopLabels.contains(where: { $0.id == "shared_tag" && $0.displayID == displayB }))
    }

    @MainActor
    func testMalformedJSONClearSelectorsRejectedWithoutClearingDesktopOrCanvas() async throws {
        let displayID: CGDirectDisplayID = 701
        let (state, session, _, cleanup) = try makeSession(displayID: displayID)
        defer { cleanup() }

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id board title "Board" 40,40,360,260"#, pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 60,60,180,140 cyan id c_box canvas board", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 500,120,640,220 red id d_box", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen pink 5 520,300 660,360", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let malformedPayloads = [
            #"{"command":"clear","id":42}"#,
            #"{"command":"clear","id":""}"#,
            #"{"command":"clear","id":"   "}"#,
            #"{"command":"clear","id":null}"#,
            #"{"command":"clear","canvas":99}"#,
            #"{"command":"clear","canvas":"  "}"#,
            #"{"command":"clear","id":"d_box","canvas":"bad canvas!"}"#,
            #"{"command":"annotations.clear","id":123}"#,
        ]
        for payload in malformedPayloads {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseAppActionJSON(Data(payload.utf8), pictureBounds: pictureBounds),
                "Malformed selector payload '\(payload)' must fail closed and throw"
            )
        }

        // Defense-in-depth at executor layer: programmatic whitespace `Placement(id: "   ")` must also throw and clear nothing.
        let badProgrammatic = SkydiveAppEvent.Command(
            kind: .annotationsClear,
            placement: SkydiveAppEvent.Placement(id: "   ")
        )
        do {
            _ = try await session.executeCommandForTesting(badProgrammatic)
            XCTFail("Executor must reject whitespace-only clear selector")
        } catch {
            // Expected fail-closed error.
        }

        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "d_box" }))
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: displayID).count, 1)
        XCTAssertEqual(session.drawingOverlay.allDrawings(for: .canvas("board")).map(\.id), ["c_box"])
    }

    @MainActor
    func testCrossPIDPlatterClearPreservesOtherAppsHiddenPillAndSingleIDNamespaceReplacesAcrossKinds() async throws {
        let displayID: CGDirectDisplayID = 701
        let frontmostBox = SCFTLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 5100))
        let (state, session, _, cleanup) = try makeSession(displayID: displayID, frontmostBox: frontmostBox)
        defer { cleanup() }

        // App A (pid 5100) places a persistent named pill inside (500..760, 200..380).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 540,260 id app_a_pill:Hidden AppA Pill", pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.inkLayer.texts(forDisplay: displayID).first?.ownerPID, 5100)

        // Switch to App B (pid 9999), create overlapping platter + App B pill, and selectively clear platter.
        frontmostBox.value = ("AppB", "com.example.appb", 9999)
        state.activeExternalAppPID = 9999
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 500,200,760,380 id app_b_platter", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 540,300 id app_b_pill:AppB Pill", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id app_b_platter", pictureBounds: pictureBounds)
        )

        XCTAssertFalse(session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "app_b_pill" }), "Same-PID pill inside App B platter must clear")
        XCTAssertTrue(
            session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "app_a_pill" && $0.ownerPID == 5100 }),
            "App B clearing its platter must NEVER cascade-delete App A's hidden persistent pill"
        )

        // Also test hover-× dismissal path (`handleGlassPlatterDismissed`) protects App A's hidden pill!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 500,200,760,380 id app_b_platter2", pictureBounds: pictureBounds)
        )
        session.handleGlassPlatterDismissed(platterID: "app_b_platter2")
        XCTAssertTrue(
            session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "app_a_pill" && $0.ownerPID == 5100 }),
            "Hover-× dismissal of App B platter must also preserve App A's hidden persistent pill"
        )

        // Unified single ID namespace per scope on creation: creating `id ring` replaces prior cross-kind `id ring`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,220,180 red id ring", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "ring" }))

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 120,120 id ring:Ring Text", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(
            session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "ring" }),
            "Creating `ink text1 ... id ring` must replace prior desktop drawing `id ring` in the same scope"
        )
        XCTAssertTrue(session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "ring" }))

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 300,300,60 blue id ring", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(
            session.inkLayer.texts(forDisplay: displayID).contains(where: { $0.name == "ring" }),
            "Creating `circle ... id ring` must replace prior `ink text1 ... id ring` in the same scope"
        )
        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: displayID).filter { $0.id == "ring" }.count, 1)
    }

    func testRetiredStreamNeverInvokesLiveFrameListener() async throws {
        let overlays = CaptureVisibleOverlayWindowRegistry()
        let streamBox = SCFTLockedBox<[SCFTMockCaptureStream]>([])
        let manager = ScreenCaptureManager(overlays: overlays) { _ in
            let s = SCFTMockCaptureStream()
            streamBox.mutate { $0.append(s) }
            return ScreenCaptureManager.StartedStream(source: s, pixelWidth: 1280, overlays: overlays.snapshot)
        }
        defer { manager.stopStream() }

        await manager.requestStream(for: 101)?.value
        let streamA = try XCTUnwrap(streamBox.value.first)

        let listenerCalls = SCFTLockedBox<Int>(0)
        manager.setLiveFrameTracking(enabled: true, fps: 30, targetDisplayID: 101) { _, _, _ in
            listenerCalls.mutate { $0 += 1 }
        }

        // Switch stream to display 202 so streamA becomes retired.
        await manager.requestStream(for: 202)?.value
        let streamB = try XCTUnwrap(streamBox.value.last)
        XCTAssertTrue(streamA !== streamB)

        let pb = try makeSyntheticPixelBuffer()
        // Ingesting a late buffer from retired `streamA` must NEVER invoke `liveFrameListener`.
        manager.ingestLivePixelBuffer(
            pb,
            fromStream: streamA,
            at: 500.0,
            nowMonotonic: 500.0,
            thumbnailExtractor: { _ in [UInt8](repeating: 1, count: 640) }
        )
        XCTAssertEqual(listenerCalls.value, 0, "Retired stream must NEVER invoke liveFrameListener")

        // Even if `streamA` was active at check 1 and retired mid-thumbnail-extraction before check 2,
        // the `isCurrentStream` guard outside the lock must suppress the stale listener call.
        manager.ingestLivePixelBuffer(
            pb,
            fromStream: streamB,
            at: 501.0,
            nowMonotonic: 501.0,
            thumbnailExtractor: { _ in
                manager.stopStream()
                return [UInt8](repeating: 2, count: 640)
            }
        )
        XCTAssertEqual(listenerCalls.value, 0, "Stream retired mid-frame must NOT invoke stale listener outside the lock")
    }

    func testEqualAreaCrossingStationaryBottomClampRightFlushBoxClampAndExtendedOcclusionReacquisition() {
        let displayID: CGDirectDisplayID = 701
        let geom = DisplayGeometry(
            displayID: displayID, originX: 0, originY: 0,
            screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0
        )

        func faceBox(cx: CGFloat, cy: CGFloat = 0.40, size: CGFloat = 0.20) -> DetectedFaceObservation {
            DetectedFaceObservation(
                visionBoundingBox: CGRect(x: cx - size * 0.5, y: (1.0 - cy) - size * 0.5, width: size, height: size)
            )
        }

        // 1. Equal-area crossing (both faces identical 0.20 x 0.20 area): velocity prediction + optimal matching keeps IDs intact!
        var crossStates = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "ethan", displayID: displayID, baseNormPoint: CGPoint(x: 0.30, y: 0.24), kind: .drawingLabel("ethan")
            )),
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "michael", displayID: displayID, baseNormPoint: CGPoint(x: 0.70, y: 0.24), kind: .drawingLabel("michael")
            )),
        ]
        let steps: [(t: TimeInterval, eX: CGFloat, mX: CGFloat)] = [
            (0.000, 0.30, 0.70),
            (0.033, 0.36, 0.64),
            (0.066, 0.42, 0.58),
            (0.100, 0.48, 0.52),
            (0.133, 0.54, 0.46), // Crossing with IDENTICAL face areas!
            (0.166, 0.60, 0.40),
        ]
        for s in steps {
            _ = FaceAnchorMatcher.step(
                states: &crossStates,
                faces: [faceBox(cx: s.mX, size: 0.20), faceBox(cx: s.eX, size: 0.20)],
                streamDisplayID: displayID,
                geometry: geom,
                at: s.t
            )
        }
        XCTAssertEqual(crossStates[0].lockedFaceCenter?.x ?? 0, 0.60, accuracy: 0.001, "Equal-area Ethan must not swap")
        XCTAssertEqual(crossStates[1].lockedFaceCenter?.x ?? 0, 0.40, accuracy: 0.001, "Equal-area Michael must not swap")

        // 2. Stationary face near bottom (`y = 0.955`): unified `[0.02, 0.96]` clamp produces ZERO frame-2 jump!
        var bottomState = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "low_pill", displayID: displayID, baseNormPoint: CGPoint(x: 0.50, y: 0.955), kind: .drawingLabel("low_pill")
            ))
        ]
        let lowFace = faceBox(cx: 0.50, cy: 0.80, size: 0.16)
        _ = FaceAnchorMatcher.step(states: &bottomState, faces: [lowFace], streamDisplayID: displayID, geometry: geom, at: 1.0)
        let frame2 = FaceAnchorMatcher.step(states: &bottomState, faces: [lowFace], streamDisplayID: displayID, geometry: geom, at: 1.033)
        XCTAssertEqual(frame2["low_pill"]?.height ?? 999, 0.0, accuracy: 0.001, "Stationary face near y=0.955 must produce zero artificial vertical jump")

        // 3. Right-flush tracked box (`normBounds.maxX == 1.0`): face moves right +128pt -> published offset clamps strictly <= 0!
        var flushState = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "right_box",
                displayID: displayID,
                baseNormPoint: CGPoint(x: 0.95, y: 0.30),
                normBounds: CGRect(x: 0.90, y: 0.25, width: 0.10, height: 0.10),
                kind: .drawingShape("right_box")
            ))
        ]
        _ = FaceAnchorMatcher.step(states: &flushState, faces: [faceBox(cx: 0.80, cy: 0.40)], streamDisplayID: displayID, geometry: geom, at: 2.0)
        let flushMoved = FaceAnchorMatcher.step(states: &flushState, faces: [faceBox(cx: 0.90, cy: 0.40)], streamDisplayID: displayID, geometry: geom, at: 2.033)
        XCTAssertLessThanOrEqual(flushMoved["right_box"]?.width ?? 999, 0.001, "Right-flush box must never publish positive offscreen X offset")

        // 4. Extended occlusion (>= 2.5s) releases stale lock and reacquires shifted returning face via 0.42 initial gate!
        var occState = [
            FaceAnchorTrackState(descriptor: FaceTrackedAnchorDescriptor(
                anchorID: "ethan", displayID: displayID, baseNormPoint: CGPoint(x: 0.30, y: 0.25), kind: .drawingLabel("ethan")
            ))
        ]
        _ = FaceAnchorMatcher.step(states: &occState, faces: [faceBox(cx: 0.30, cy: 0.40)], streamDisplayID: displayID, geometry: geom, at: 10.0)
        XCTAssertNotNil(occState[0].lockedFaceCenter)

        // Occluded for 2.6s (>= 2.5s lockReleaseOcclusionSeconds): lock is released while holding visual position.
        _ = FaceAnchorMatcher.step(states: &occState, faces: [], streamDisplayID: displayID, geometry: geom, at: 10.5)
        _ = FaceAnchorMatcher.step(states: &occState, faces: [], streamDisplayID: displayID, geometry: geom, at: 13.1)
        XCTAssertNil(occState[0].lockedFaceCenter, "Stale lock must release after >= 2.5s occlusion")

        // Returning face shifted +0.30 (exceeds 0.22 tracking gate, within 0.42 initial gate) reacquires cleanly!
        let reacquired = FaceAnchorMatcher.step(states: &occState, faces: [faceBox(cx: 0.60, cy: 0.40)], streamDisplayID: displayID, geometry: geom, at: 13.2)
        XCTAssertEqual(occState[0].lockedFaceCenter?.x ?? 0, 0.60, accuracy: 0.001, "Returning face shifted +0.30 must reacquire via 0.42 initial gate")
        XCTAssertGreaterThan(reacquired["ethan"]?.width ?? 0, 100.0, "Reacquired anchor must glide smoothly toward shifted returning face")
    }

    @MainActor
    func testSelectiveClearInvalidatesLiveHoverTargetProtectsCanvasSameIDAndClusterUsesPerMemberOffsets() async throws {
        let displayID: CGDirectDisplayID = 701
        let screen = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let frame = try makeDisplayFrame(displayID: displayID, screenRect: screen)
        let (state, session, _, cleanup) = try makeSession(
            displayID: displayID,
            screenRect: screen,
            frameBox: SCFTLockedBox(frame)
        )
        defer { cleanup() }

        let panel = DesktopCanvasPanelController(state: state)
        panel.show()
        defer { panel.hide() }

        // 1. Desktop named `ink text1` `"note"` + another surviving desktop box + canvas `board` label `"note"`.
        let setup = [
            #"canvas open id board title "Board" 40,40,360,260"#,
            "label 80,80 white id note canvas board : Canvas Note",
            "box 700,120,860,220 red id survivor_box",
            "ink text1 white 18 500,180 id note:Desktop Note",
        ]
        for line in setup {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        let desktopNote = try XCTUnwrap(state.visibleDesktopLabels.first(where: { $0.persistentName == "note" }))
        panel.setInkCloseTargetForTesting(.label(id: desktopNote.id, bounds: CGRect(x: 500, y: 180, width: 120, height: 30)))
        XCTAssertNotNil(panel.activeInkCloseTargetForTesting)

        // Running `clear id note` on desktop removes ONLY desktop `note`, immediately invalidates stale hover target
        // (even though `survivor_box` remains!), and leaves canvas `note` 100% intact.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear id note", pictureBounds: pictureBounds)
        )
        XCTAssertNil(panel.activeInkCloseTargetForTesting, "Selective clear must immediately invalidate live hover target even when other desktop overlays remain")
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("board")).contains(where: { $0.id == "note" }))

        // Negative control: even a stale desktop dismiss targeting `"note"` must NEVER delete canvas `"note"`.
        panel.dismissInkCloseTargetForTesting(.label(id: "note", bounds: CGRect(x: 500, y: 180, width: 120, height: 30)))
        state.onFloatingLabelDismissed?("note")
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(
            session.drawingOverlay.allDrawings(for: .canvas("board")).contains(where: { $0.id == "note" }),
            "Desktop hover-× dismiss must NEVER fall through and delete a canvas drawing with the same ID"
        )
        XCTAssertTrue(state.labels(forCanvas: "board").contains(where: { $0.id == "note" }))

        // 2. Mixed tracked + untracked `inkCluster`: member 0 untracked (`offset = .zero`), member 1 tracked (`+20, +12`,
        //    live edge-to-edge gap ~27.7pt <= 36pt so both stay in the same cluster).
        //    Hit-test close-box bounds MUST translate each member by its OWN face offset (not `memberShapes.first`!).
        let untrackedStroke = DrawnShape(
            kind: .pen,
            color: .parse("cyan"),
            lineWidth: 4,
            points: [CGPoint(x: 200, y: 200), CGPoint(x: 240, y: 200)],
            shapeID: "ink_mix00001",
            displayID: displayID,
            trackFace: false
        )
        let trackedStroke = DrawnShape(
            kind: .pen,
            color: .parse("pink"),
            lineWidth: 4,
            points: [CGPoint(x: 245, y: 200), CGPoint(x: 280, y: 200)],
            shapeID: "ink_mix00002",
            displayID: displayID,
            trackFace: true,
            faceAnchorID: "ink_mix00002"
        )
        let offsets: [String: CGSize] = ["ink_mix00002": CGSize(width: 20, height: 12)]

        // Cursor hovering the tracked stroke at its live shifted position `(280, 212)` must hit the cluster
        // and produce union bounds spanning BOTH untracked `(200..240, 200)` and shifted tracked `(265..300, 212)`.
        let hit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 280, y: 212),
                shapes: [untrackedStroke, trackedStroke],
                labels: [],
                platters: [],
                displayBounds: screen,
                faceTrackingOffsets: offsets
            )
        )
        guard case .inkCluster(_, _, let unionBounds, let memberBounds) = hit else {
            return XCTFail("Expected .inkCluster hit for mixed tracked/untracked cluster")
        }
        XCTAssertEqual(memberBounds.count, 2)
        XCTAssertEqual(memberBounds[0].minX, 200, accuracy: 3.0, "Untracked member 0 must keep its base X")
        XCTAssertEqual(memberBounds[1].maxX, 300, accuracy: 3.0, "Tracked member 1 must reflect its own +20pt X offset")
        XCTAssertEqual(memberBounds[1].midY, 212, accuracy: 3.0, "Tracked member 1 must reflect its own +12pt Y offset")
        XCTAssertGreaterThanOrEqual(unionBounds.maxX, 298, "Cluster union bounds must include member 1's individual face offset")
        XCTAssertGreaterThanOrEqual(unionBounds.maxY, 210, "Cluster union bounds must include member 1's individual Y offset")

        // When the tracked member drifts far away (`+300, +40`, live gap >> 36pt), live-translated
        // Union-Find separates it cleanly from the stationary stroke at its old origin.
        let farOffsets: [String: CGSize] = ["ink_mix00002": CGSize(width: 300, height: 40)]
        let farHit = try XCTUnwrap(
            InkCloseHitTester.hitTest(
                cursorCGPoint: CGPoint(x: 560, y: 240),
                shapes: [untrackedStroke, trackedStroke],
                labels: [],
                platters: [],
                displayBounds: screen,
                faceTrackingOffsets: farOffsets
            )
        )
        guard case .inkCluster(_, let farIDs, _, let farMemberBounds) = farHit else {
            return XCTFail("Expected separated .inkCluster hit for far-drifted tracked stroke")
        }
        XCTAssertEqual(farIDs, [trackedStroke.id])
        XCTAssertEqual(farMemberBounds.count, 1)
    }
}
