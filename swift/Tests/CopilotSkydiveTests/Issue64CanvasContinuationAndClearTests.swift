import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor Issue64MockTransport: RealtimeTransport {
    struct SentMessage: Sendable {
        let text: String
        let attachedImageCount: Int
        let triggerResponse: Bool
    }

    private(set) var sentMessages: [SentMessage] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func connected() async -> Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentMessages.append(
            SentMessage(
                text: text,
                attachedImageCount: attachedJPEG == nil ? 0 : 1,
                triggerResponse: triggerResponse
            )
        )
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentMessages.append(
            SentMessage(
                text: text,
                attachedImageCount: attachedImages.count,
                triggerResponse: triggerResponse
            )
        )
    }

    func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

final class Issue64CanvasContinuationAndClearTests: XCTestCase {

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID = 401,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440),
        imageWidth: Int = 1280,
        imageHeight: Int = 720
    ) -> CapturedFrame {
        let base = makeSharedSyntheticFrame(
            screenRect: screenRect,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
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
            cgImage: base.cgImage,
            jpegData: base.jpegData,
            geometry: geom,
            thumbnail: base.thumbnail,
            capturedAt: base.capturedAt
        )
    }

    @MainActor
    private func makeSession(
        displayID: CGDirectDisplayID = 401,
        transport: Issue64MockTransport = Issue64MockTransport(),
        clickHook: (@Sendable (CGPoint, String, Int, [String]) async -> Void)? = nil,
        moveHook: (@Sendable (CGPoint) async -> Void)? = nil
    ) -> (state: AppState, session: DesktopSession, transport: Issue64MockTransport, cleanup: () -> Void) {
        _ = NSApplication.shared
        let suiteName = "skydive.test.issue64.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let state = AppState(userDefaults: defaults)
        // Non-1.0 ptScale (2.0): 1280x720 picture -> 2560x1440 screen.
        let frame = makeDisplayFrame(
            displayID: displayID,
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            audioStart: {},
            clickAction: clickHook,
            moveAction: moveHook,
            frontmostApp: { ("Safari", "com.apple.Safari", 2064) },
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
        return (state, session, transport, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Pure Continuation Decision Helper Matrix

    func testPureShouldContinueAfterResponsePriorityMatrix() {
        // Keep `observationRequiringCommands` cleanly scoped to external OS & observation commands (not `.canvas`).
        XCTAssertFalse(DesktopSession.observationRequiringCommands.contains(.canvas))
        XCTAssertTrue(DesktopSession.observationRequiringCommands.contains(.canvasList))
        XCTAssertTrue(DesktopSession.observationRequiringCommands.contains(.click))
        XCTAssertTrue(DesktopSession.observationRequiringCommands.contains(.inspect))

        let canvasOpen = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .open)
        let canvasClear = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .clear)
        let canvasFocus = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .focus)
        let canvasMove = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .move)
        let canvasResize = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .resize)
        let canvasRename = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .rename)
        let canvasClose = SkydiveAppEvent.Command(kind: .canvas, canvasOperation: .close)
        let clearCmd = SkydiveAppEvent.Command(kind: .annotationsClear)
        let taskActivate = SkydiveAppEvent.Command(kind: .taskActivate, taskID: "t1")
        let taskDismiss = SkydiveAppEvent.Command(kind: .taskDismiss, taskID: "t1")
        let taskFinish = SkydiveAppEvent.Command(kind: .taskFinish, taskID: "t1")
        let angleCmd = SkydiveAppEvent.Command(kind: .angle, angleDegrees: 45)
        let confirmCancel = SkydiveAppEvent.Command(kind: .confirmCancel)
        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
        let boxCmd = SkydiveAppEvent.Command(kind: .box)
        let platterCmd = SkydiveAppEvent.Command(kind: .platter)
        let labelCmd = SkydiveAppEvent.Command(kind: .label, text: "Done!")
        let inkText1 = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(tool: .text1, gesture: .text, text: "Done!")
        )
        let inkPenDown = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(tool: .pen, gesture: .down, points: [SkydiveAppEvent.Point(x: 100, y: 100)])
        )
        let inkPenUp = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(tool: .pen, gesture: .up)
        )
        let inkBgOn = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .on, color: "black")
        )
        let inkEraserDown = SkydiveAppEvent.Command(
            kind: .ink,
            ink: SkydiveAppEvent.Ink(tool: .eraser, gesture: .down, points: [SkydiveAppEvent.Point(x: 100, y: 100)])
        )

        // Rule 1: Explicit termination (`stop` / `hangup`) always wins -> false.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [canvasOpen, clickCmd],
            errorDiagnostics: ["err"],
            visualReplyTexts: [],
            stoppedByControlCommand: true,
            hungUpByControlCommand: false,
            hasActiveTask: true
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [canvasOpen],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: true,
            hasActiveTask: false
        ))

        // Rule 2: Error diagnostics always continue -> true.
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [],
            errorDiagnostics: ["Rejected line"],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))

        // Rule 3: External OS / observation commands always continue -> true (even with ink text1).
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [clickCmd, inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))

        // Rule 4: Pure prose reply (0 commands) -> false.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))

        // Rule 5: `task.finish` checks whether a next queued task is now active.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [taskFinish],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [taskFinish],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: true
        ))

        // Rule 6: Non-terminal prep/state-setup commands without `stop` -> true.
        for prep in [canvasOpen, canvasClear, canvasFocus, canvasMove, canvasResize, canvasRename,
                     clearCmd, taskActivate, taskDismiss, angleCmd, confirmCancel, inkPenDown, inkBgOn, inkEraserDown] {
            XCTAssertTrue(
                DesktopSession.shouldContinueAfterResponse(
                    executedCommands: [prep],
                    errorDiagnostics: [],
                    visualReplyTexts: [],
                    stoppedByControlCommand: false,
                    hungUpByControlCommand: false,
                    hasActiveTask: false
                ),
                "Expected prep command \(prep.kind.rawValue) without stop to continue"
            )
        }

        // `canvas close`-only stays terminal -> false; `canvas close` + `canvas open` continues -> true.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [canvasClose],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [canvasClose, canvasOpen],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))

        // Rule 7: Terminal visual answer compatibility -> false when no trailing prep & no unclosed ink tool.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [platterCmd, labelCmd],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [clearCmd, inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkBgOn, inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkPenDown, inkPenUp, inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkText1, canvasClose],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))

        // Prep AFTER visual reply or unclosed ink tool -> true.
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkText1, canvasOpen],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkPenDown, inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [inkText1],
            errorDiagnostics: [],
            visualReplyTexts: ["Done!"],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false,
            hasActiveInkTool: true
        ))

        // Rule 8: Remaining non-terminal drawing command without `stop` -> true.
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [boxCmd],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: false,
            hasActiveTask: false
        ))
    }

    // MARK: - 2. Exact Issue #64 Reproduction (`prose + canvas open` without `stop`) & Tier-2 Bounds Feedback

    @MainActor
    func testProsePlusCanvasOpenWithoutStopContinuesWithExplicitCanvasBoundsInTier2AndOverlayContext() async throws {
        let (state, session, transport, cleanup) = makeSession()
        defer { cleanup() }

        // Exact Issue #64 Turn 2 wire output (`5f1ef3af`): prose opener + `canvas open`, no `stop`.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        给你画一朵花。
        canvas open title "一朵花" 270,80,790,530
        """))
        session.dispatchEventForTesting(.responseDone)

        let continued = await waitUntil { await transport.sentMessages.count == 1 }
        XCTAssertTrue(continued, "Prose + `canvas open` without `stop` must trigger a continuation turn")

        let header = (await transport.sentMessages)[0].text
        XCTAssertTrue(header.contains("canvas_1"), "Continuation header must include opened canvas ID: \(header)")
        XCTAssertTrue(header.contains("[focused]"), "Continuation header must include [focused] marker: \(header)")
        XCTAssertTrue(header.contains("\"一朵花\""), "Continuation header must include canvas title: \(header)")
        XCTAssertTrue(header.contains("270,80,790,530"), "Continuation header must include exact (x1,y1,x2,y2) picture bounds: \(header)")
        XCTAssertTrue(header.contains("520x450"), "Continuation header must include canvas dimensions: \(header)")
        XCTAssertTrue(
            header.contains("Active canvases (visible in screenshot; draw inside bounds):"),
            "Tier-2 header must identify visible floating canvases and their bounds: \(header)"
        )
        XCTAssertTrue(
            header.contains("For vector shapes, platter and label, explicitly specify canvas <id> (e.g. circle 300,250,40 yellow canvas a). Ink uses spatial targeting."),
            "Tier-2 header must include explicit vector canvas binding hint: \(header)"
        )

        // Verify `buildVisibleOverlayContext()` also includes id, [focused], title, and picture coordinates.
        let overlayContext = session.buildVisibleOverlayContext()
        XCTAssertTrue(overlayContext.contains("canvas_1 [focused] \"一朵花\" (270,80,790,530; 520x450)"), "Unexpected overlay context: \(overlayContext)")

        // Verify canvas projected to AppState at 2.0x ptScale (`270..790` -> `540..1580`, `80..530` -> `160..1060`).
        let board = try XCTUnwrap(state.floatingCanvases.first(where: { $0.id == "canvas_1" }))
        XCTAssertEqual(board.title, "一朵花")
        XCTAssertEqual(board.screenRect.minX, 540, accuracy: 0.5)
        XCTAssertEqual(board.screenRect.minY, 160, accuracy: 0.5)
        XCTAssertEqual(board.screenRect.width, 1040, accuracy: 0.5)
        XCTAssertEqual(board.screenRect.height, 900, accuracy: 0.5)

        // Follow-up turn draws a flower inside the canvas and emits `stop` -> completes cleanly with no 2nd continuation.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        circle 530,305,40 yellow fill yellow canvas canvas_1 id center
        stop
        """))
        session.dispatchEventForTesting(.responseDone)

        let drewCircle = await waitUntil {
            await MainActor.run {
                state.shapes(forCanvas: "canvas_1").contains(where: { $0.shapeID == "center" })
            }
        }
        XCTAssertTrue(drewCircle)
        try await Task.sleep(nanoseconds: 60_000_000)
        let totalMessages = await transport.sentMessages.count
        XCTAssertEqual(totalMessages, 1, "Drawing + explicit stop must not trigger another continuation")
    }

    // MARK: - 3. End-to-End Continuation vs Termination Matrix

    @MainActor
    func testEndToEndContinuationAndTerminationCases() async throws {
        // 3a. `canvas open` + `stop` -> terminates (0 continuations).
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("""
            给你开好画板了。
            canvas open id board1 title "草稿" 100,100,600,450
            stop
            """))
            session.dispatchEventForTesting(.responseDone)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 0, "canvas open + stop must terminate without continuation")
        }

        // 3b. `prose + canvas close` without `stop` -> stays terminal (0 continuations).
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(#"canvas open id b1 title "Temp" 100,100,500,400"#, pictureBounds: pictureBounds)
            )
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("""
            已为你关掉画板。
            canvas close id b1
            """))
            session.dispatchEventForTesting(.responseDone)
            let closed = await waitUntil { session.canvasWindows.listCanvases().isEmpty }
            XCTAssertTrue(closed)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 0, "prose + canvas close without stop must stay terminal")
        }

        // 3c. `prose + clear` without `stop` -> continues (1 continuation).
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("先清一下旧标注。\nclear\n"))
            session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await transport.sentMessages.count == 1 }
            XCTAssertTrue(continued, "prose + clear without stop must continue")
        }

        // 3d. `prose + canvas clear id b1` without `stop` -> continues (1 continuation) with canvas bounds.
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(#"canvas open id b1 title "花" 200,100,700,480"#, pictureBounds: pictureBounds)
            )
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("清空画板重画。\ncanvas clear id b1\n"))
            session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await transport.sentMessages.count == 1 }
            XCTAssertTrue(continued, "prose + canvas clear id without stop must continue")
            let header = (await transport.sentMessages)[0].text
            XCTAssertTrue(header.contains("200,100,700,480"), "Continuation after canvas clear must preserve bounds: \(header)")
        }

        // 3e. `prose + ink pen down` (unclosed) without `stop` -> continues (1 continuation).
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("开始起笔。\nink pen down pink 5 300,200\n"))
            session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await transport.sentMessages.count == 1 }
            XCTAssertTrue(continued, "prose + unclosed ink pen down without stop must continue")
        }

        // 3f. Pure prose (0 commands) -> terminates (0 continuations).
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("好的，请问还想画什么？\n"))
            session.dispatchEventForTesting(.responseDone)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 0, "Pure prose must terminate without continuation")
        }

        // 3g. `prose + ink text1` (no `stop`) -> terminates (0 continuations).
        do {
            let (state, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("好了。\nink text1 cyan 20 400,200:已经完成\n"))
            session.dispatchEventForTesting(.responseDone)
            let rendered = await waitUntil {
                await MainActor.run { state.floatingLabels.contains(where: { $0.text == "已经完成" }) }
            }
            XCTAssertTrue(rendered)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 0, "prose + ink text1 without stop must terminate cleanly")
        }

        // 3h. `prose + platter + label` (no `stop`) -> terminates (0 continuations).
        do {
            let (state, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("""
            给你整理好了。
            platter 300,120,760,260 tint black radius 16 id card_bg
            label 320,145 white style body id card_txt : 汇总完成
            """))
            session.dispatchEventForTesting(.responseDone)
            let rendered = await waitUntil {
                await MainActor.run { state.floatingLabels.contains(where: { $0.id == "card_txt" }) }
            }
            XCTAssertTrue(rendered)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 0, "prose + platter + label without stop must terminate cleanly")
        }

        // 3i. `click + ink text1` (no `stop`) -> continues (1 continuation).
        do {
            let clicked = SharedLockedBox<Int>(0)
            let (_, session, transport, cleanup) = makeSession(
                clickHook: { _, _, _, _ in clicked.mutate { $0 += 1 } }
            )
            defer { cleanup() }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("""
            move 400,300
            click
            ink text1 cyan 20 400,200:已点击
            """))
            session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await transport.sentMessages.count == 1 }
            XCTAssertTrue(continued, "click + ink text1 without stop must continue to observe post-click screen")
            XCTAssertEqual(clicked.value, 1)
        }

        // 3j. `task.finish` with queued next task continues; final `task.finish` terminates.
        do {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.appSession.enqueueTask(id: "t1", title: "Step 1", activateImmediately: true)
            session.appSession.enqueueTask(id: "t2", title: "Step 2", activateImmediately: false)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("第一步完成。\ntask.finish t1\n"))
            session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await transport.sentMessages.count == 1 }
            XCTAssertTrue(continued, "task.finish that auto-activates a queued task must continue")
            XCTAssertEqual(session.appSession.activeTask()?.id, "t2")

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("全部完成。\ntask.finish t2\n"))
            session.dispatchEventForTesting(.responseDone)
            let taskFinished = await waitUntil { session.appSession.activeTask() == nil }
            XCTAssertTrue(taskFinished)
            try await Task.sleep(nanoseconds: 80_000_000)
            let count = await transport.sentMessages.count
            XCTAssertEqual(count, 1, "Final task.finish with no remaining queued task must terminate")
        }
    }

    // MARK: - 4. `canvas clear id <X>`, `canvas clear`, and `canvas close id <X>` Isolation & Anti-Resurrection

    @MainActor
    func testCanvasClearByIDRemovesOnlyTargetCanvasDrawingsLabelsPlattersAndInkWithoutResurrection() async throws {
        let display1: CGDirectDisplayID = 401
        let display2: CGDirectDisplayID = 402
        let (state, session, _, cleanup) = makeSession(displayID: display1)
        defer { cleanup() }

        // 1. Create desktop annotations & desktop ink BEFORE opening canvases
        //    (including a desktop stroke at (200,200)-(260,240) that later falls under Canvas A's frame!).
        for line in [
            "box 20,20,80,80 green id desktop_box",
            "label 20,520 white id desktop_label : Desktop Label",
            "ink pen red 4 200,200 260,240",
            "ink text1 white 18 30,600:Desktop Ink",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }

        // 2. Open Canvas A and Canvas B, populate both with vector shapes, platters, labels, ink strokes, and ink text1.
        for line in [
            #"canvas open id a title "Canvas A" 100,100,500,400"#,
            "box 120,120,220,220 red canvas a id a_box",
            "platter 130,240,340,340 tint cyan canvas a id a_platter",
            "label 140,260 white canvas a id a_label : Label A",
            "ink pen pink 5 160,160 280,220",
            "ink text1 cyan 18 170,170:Ink A",
            #"canvas open id b title "Canvas B" 620,100,1020,400"#,
            "box 640,120,740,220 blue canvas b id b_box",
            "platter 650,240,860,340 tint purple canvas b id b_platter",
            "label 660,260 white canvas b id b_label : Label B",
            "ink pen yellow 5 680,160 800,220",
            "ink text1 yellow 18 690,170:Ink B",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()

        // Sanity-check populated state before clearing Canvas A.
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["a", "b"])
        XCTAssertEqual(state.shapes(forCanvas: "a").count, 2, "Canvas A must have a_box + pink ink stroke")
        XCTAssertEqual(state.labels(forCanvas: "a").count, 2, "Canvas A must have a_label + Ink A")
        XCTAssertEqual(state.platters(forCanvas: "a").count, 1)
        XCTAssertEqual(state.shapes(forCanvas: "b").count, 2)
        XCTAssertEqual(state.labels(forCanvas: "b").count, 2)
        XCTAssertEqual(state.platters(forCanvas: "b").count, 1)
        XCTAssertEqual(state.visibleDesktopShapes.count, 2, "Desktop must keep desktop_box + pre-existing desktop ink stroke")
        XCTAssertEqual(state.visibleDesktopLabels.count, 2, "Desktop must keep desktop_label + Desktop Ink")

        // 3. Execute `canvas clear id a` -> wipes ONLY Canvas A while keeping Canvas A open and preserving Canvas B & Desktop!
        let clearSummary = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas clear id a", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(clearSummary.summary.contains("a"))
        XCTAssertTrue(clearSummary.summary.contains("100,100,500,400"))

        let clearedSynced = await waitUntil {
            await MainActor.run {
                state.shapes(forCanvas: "a").isEmpty
                    && state.labels(forCanvas: "a").isEmpty
                    && state.platters(forCanvas: "a").isEmpty
            }
        }
        XCTAssertTrue(clearedSynced, "canvas clear id a must wipe shapes, labels, platters, and ink on canvas A")

        // Canvas A remains open; canonical storage for `.canvas("a")` is empty.
        XCTAssertTrue(session.canvasWindows.listCanvases().contains(where: { $0.id == "a" }))
        XCTAssertTrue(state.floatingCanvases.contains(where: { $0.id == "a" }))
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("a")).isEmpty)
        XCTAssertFalse(session.inkLayer.strokes.contains(where: { $0.targetCanvasID == "a" }))
        XCTAssertFalse(session.inkLayer.texts.contains(where: { $0.targetCanvasID == "a" }))

        // Canvas B and Desktop items (including pre-existing overlapping desktop stroke!) are untouched.
        XCTAssertEqual(state.shapes(forCanvas: "b").count, 2)
        XCTAssertEqual(state.labels(forCanvas: "b").count, 2)
        XCTAssertEqual(state.platters(forCanvas: "b").count, 1)
        XCTAssertEqual(state.visibleDesktopShapes.count, 2)
        XCTAssertEqual(state.visibleDesktopLabels.count, 2)

        // 4. Multi-display round-trip (`Display 1 -> Display 2 -> Display 1`) must NOT resurrect Canvas A's cleared items.
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.syncDrawingOverlayToAppStateForTesting()
        session.drawingOverlay.setActiveDisplay(display1)
        session.inkLayer.setActiveDisplay(display1)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(state.shapes(forCanvas: "a").isEmpty)
        XCTAssertTrue(state.labels(forCanvas: "a").isEmpty)
        XCTAssertTrue(state.platters(forCanvas: "a").isEmpty)
        XCTAssertEqual(state.shapes(forCanvas: "b").count, 2)
        XCTAssertEqual(state.visibleDesktopShapes.count, 2)

        // 5. `canvas close id b` cleans canonical storage so reopening `b` never resurrects old drawings/ink.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas close id b", pictureBounds: pictureBounds)
        )
        let bClosed = await waitUntil {
            await MainActor.run { !state.floatingCanvases.contains(where: { $0.id == "b" }) }
        }
        XCTAssertTrue(bClosed)
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("b")).isEmpty)
        XCTAssertFalse(session.inkLayer.strokes.contains(where: { $0.targetCanvasID == "b" }))
        XCTAssertFalse(session.inkLayer.texts.contains(where: { $0.targetCanvasID == "b" }))
        XCTAssertEqual(state.visibleDesktopShapes.count, 2, "Closing canvas B must not spill its ink onto desktop")

        // 6. `canvas clear` without ID closes remaining canvases while preserving desktop annotations & ink.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas clear", pictureBounds: pictureBounds)
        )
        let allCleared = await waitUntil {
            await MainActor.run { state.floatingCanvases.isEmpty }
        }
        XCTAssertTrue(allCleared)
        XCTAssertEqual(state.visibleDesktopShapes.count, 2)
        XCTAssertEqual(state.visibleDesktopLabels.count, 2)
    }

    // MARK: - 5. Late SSE Command Delta After `.stop` Executes Is Never Executed

    @MainActor
    func testLateSSECommandDeltaAfterStopIsNeverEnqueuedOrExecuted() async throws {
        let movedCount = SharedLockedBox<Int>(0)
        let clickedCount = SharedLockedBox<Int>(0)
        let (state, session, transport, cleanup) = makeSession(
            clickHook: { _, _, _, _ in clickedCount.mutate { $0 += 1 } },
            moveHook: { _ in movedCount.mutate { $0 += 1 } }
        )
        defer { cleanup() }

        // Chunk 1 executes `before_stop` and `stop` (plus drops `queued_after_stop` in the same delta).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        box 40,40,140,140 red id before_stop
        stop
        box 50,50,150,150 orange id queued_after_stop
        """))

        let firstChunkDone = await waitUntil {
            await MainActor.run {
                !session.isCommandRunnerActive
                    && session.pendingCommandCount == 0
                    && session.drawingOverlay.allDrawings(for: .desktop).contains(where: { $0.id == "before_stop" })
            }
        }
        XCTAssertTrue(firstChunkDone, "Initial batch up to `stop` must drain cleanly")

        // Chunk 2 arrives LATER on the SAME SSE response before `.responseDone` -> must be completely locked out!
        session.dispatchEventForTesting(.assistantTextDelta("""
        box 200,200,320,320 blue id late_after_stop
        move 400,300
        click
        ink text1 cyan 24 400,200:Ghost
        """))
        session.dispatchEventForTesting(.responseDone)

        try await Task.sleep(nanoseconds: 90_000_000)

        let drawingIDs = session.drawingOverlay.allDrawings(for: .desktop).map(\.id)
        XCTAssertEqual(drawingIDs, ["before_stop"], "Neither queued nor late-streamed commands after `stop` may execute")
        XCTAssertEqual(movedCount.value, 0, "Late `move` after `stop` must never execute")
        XCTAssertEqual(clickedCount.value, 0, "Late `click` after `stop` must never execute")
        XCTAssertTrue(session.inkLayer.texts.isEmpty, "Late `ink text1` after `stop` must never render")
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.text == "Ghost" }))
        XCTAssertEqual(session.pendingCommandCount, 0)
        let sentCount = await transport.sentMessages.count
        XCTAssertEqual(sentCount, 0, "Turn terminated by `stop` must never emit a continuation")
    }

    // MARK: - 6. P1-1: Same-Delta `.patchBlock` After `.stop` Never Touches VFS

    @MainActor
    func testSameDeltaPatchBlockAfterStopNeverTouchesVFS() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue64-vfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "skydive.test.issue64.vfs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let transport = Issue64MockTransport()
        let frame = makeDisplayFrame()
        let vfs = VFSMemoryStore(rootDirectory: tempDir)
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: vfs,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                audioStart: {},
                frontmostApp: { ("Safari", "com.apple.Safari", 2064) },
                postActionSleep: { _ in }
            )
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: 1280, height: 720)
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 720)
        session.canvasWindows.pictureSize = CGSize(width: 1280, height: 720)

        // Single SSE delta containing a command before `stop`, `stop`, and a trailing VFS patch + command.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        box 40,40,140,140 red id before_stop_vfs
        stop
        *** Begin Patch
        *** Add File: task1/notes.md
        +should never be written after stop
        *** End Patch
        box 200,200,300,300 blue id after_stop_vfs
        """))
        session.dispatchEventForTesting(.responseDone)

        let ranFirst = await waitUntil {
            await MainActor.run {
                !session.isCommandRunnerActive
                    && session.drawingOverlay.allDrawings(for: .desktop).contains(where: { $0.id == "before_stop_vfs" })
            }
        }
        XCTAssertTrue(ranFirst, "Command preceding `stop` must still execute")
        try await Task.sleep(nanoseconds: 80_000_000)

        let addedContent = try? await vfs.read(path: "task1/notes.md")
        XCTAssertNil(addedContent, "VFS patch block after `stop` in the same SSE delta must never create files")
        let defaultNotes = (try? await vfs.read(path: "notes.md")) ?? ""
        XCTAssertFalse(defaultNotes.contains("should never be written after stop"))
        XCTAssertEqual(session.drawingOverlay.allDrawings(for: .desktop).map(\.id), ["before_stop_vfs"])
        let sentCount = await transport.sentMessages.count
        XCTAssertEqual(sentCount, 0)
    }

    // MARK: - 7. P1-2: `ink selection paste` onto Desktop Does Not Fall Back to Source Canvas

    @MainActor
    func testInkSelectionCutFromCanvasAndPasteToDesktopSurvivesCanvasClear() async throws {
        let (state, session, _, cleanup) = makeSession()
        defer { cleanup() }

        for line in [
            #"canvas open id a title "Canvas A" 100,100,450,350"#,
            "ink pen pink 5 150,150 220,200",
            "ink selection down 120,120",
            "ink selection up 250,230",
            "ink selection cut",
            "ink selection paste 800,550",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes.count, 1)
        XCTAssertNil(
            session.inkLayer.strokes[0].targetCanvasID,
            "Stroke pasted onto desktop coordinates must have targetCanvasID == nil, not source canvas 'a'"
        )
        XCTAssertTrue(state.shapes(forCanvas: "a").isEmpty)
        XCTAssertEqual(state.visibleDesktopShapes.count, 1)

        // Clearing Canvas A must preserve the stroke that was pasted onto the desktop.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas clear id a", pictureBounds: pictureBounds)
        )
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(session.inkLayer.strokes.count, 1, "canvas clear id a must preserve desktop-pasted stroke")
        XCTAssertEqual(state.visibleDesktopShapes.count, 1)
    }

    // MARK: - 8. P1-3: Display-Scoped Canvases & Point-Containment Stroke Targeting

    @MainActor
    func testCanvasDisplayBindingAndPointContainmentPreventMisattribution() async throws {
        let display1: CGDirectDisplayID = 401
        let display2: CGDirectDisplayID = 402
        let (state, session, _, cleanup) = makeSession(displayID: display1)
        defer { cleanup() }

        // Open Canvas A on Display 1 at (200,150,500,350).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id a title "Display 1 Board" 200,150,500,350"#, pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.canvasWindows.listCanvases().first?.displayID, display1)

        // Draw an L-shaped desktop stroke AROUND Canvas A whose boundingRect encloses Canvas A
        // even though none of its vertices lie inside Canvas A.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen green 4 100,50 100,450 600,450", pictureBounds: pictureBounds)
        )
        let aroundStroke = try XCTUnwrap(session.inkLayer.strokes.first)
        XCTAssertNil(
            aroundStroke.targetCanvasID,
            "Desktop stroke passing around a canvas must not be captured by loose boundingRect.intersects"
        )

        // Switch to Display 2 and draw at (250,220) — overlapping Canvas A's picture coordinates on Display 1.
        session.drawingOverlay.setActiveDisplay(display2)
        session.inkLayer.setActiveDisplay(display2)
        session.canvasWindows.setActiveDisplay(display2)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen blue 4 250,220 340,260", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 260,230:Display 2 Note", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertNil(
            session.inkLayer.strokes(forDisplay: display2).first?.targetCanvasID,
            "Stroke on Display 2 must never attach to Canvas A bound to Display 1"
        )
        XCTAssertNil(
            session.inkLayer.texts(forDisplay: display2).first?.targetCanvasID,
            "ink text1 on Display 2 must never attach to Canvas A bound to Display 1"
        )
        XCTAssertEqual(state.visibleDesktopShapes(forDisplay: display1).count, 1)
        XCTAssertEqual(state.visibleDesktopShapes(forDisplay: display2).count, 1)
        XCTAssertEqual(state.visibleDesktopLabels(forDisplay: display2).count, 1)

        // Clearing Canvas A on Display 1 must preserve both Display 1's around-stroke and Display 2's desktop ink.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas clear id a", pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display2).count, 1)
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display2).count, 1)
    }

    // MARK: - 9. P1-4: Native Canvas UI Clear / Move / Close Sync Back to Canonical Storage

    @MainActor
    func testNativeCanvasUIClearMoveAndCloseSyncCanonicalStorageWithoutResurrection() async throws {
        let (state, session, _, cleanup) = makeSession()
        defer { cleanup() }

        for line in [
            #"canvas open id a title "Board A" 100,100,500,400"#,
            "box 120,120,220,220 red canvas a id a_box",
            "platter 130,240,320,340 tint cyan canvas a id a_platter",
            "label 140,260 white canvas a id a_label : Note A",
            "ink pen pink 5 160,160 280,220",
            "ink text1 cyan 18 170,170:Ink A",
            #"canvas open id b title "Board B" 620,100,1020,400"#,
            "box 640,120,740,220 blue canvas b id b_box",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()

        // 1. Native trash button clears Canvas A -> canonical models must also clear so nothing resurrects.
        state.clearFloatingCanvasContents(id: "a")
        XCTAssertTrue(session.drawingOverlay.allDrawings(for: .canvas("a")).isEmpty)
        XCTAssertFalse(session.inkLayer.strokes.contains(where: { $0.targetCanvasID == "a" }))
        XCTAssertFalse(session.inkLayer.texts.contains(where: { $0.targetCanvasID == "a" }))
        XCTAssertTrue(state.shapes(forCanvas: "a").isEmpty)
        XCTAssertTrue(state.labels(forCanvas: "a").isEmpty)
        XCTAssertTrue(state.platters(forCanvas: "a").isEmpty)

        // Running `canvas.list` and clearing Canvas B must NEVER resurrect Canvas A's cleared contents.
        let listBeforeMove = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas.list", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(listBeforeMove.summary.contains("a"))
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas clear id b", pictureBounds: pictureBounds)
        )
        session.syncCanvasWindowsToAppState()
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertTrue(state.shapes(forCanvas: "a").isEmpty, "Clearing Canvas B must not resurrect Canvas A")
        XCTAssertTrue(state.labels(forCanvas: "a").isEmpty)
        XCTAssertTrue(state.platters(forCanvas: "a").isEmpty)

        // 2. Native drag moves Canvas A (`ptScale = 2.0`: screen (600,300,800x600) -> picture (300,150,700,450)).
        state.moveFloatingCanvas(id: "a", toScreenRect: CGRect(x: 600, y: 300, width: 800, height: 600))
        let listAfterMove = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas.list", pictureBounds: pictureBounds)
        )
        XCTAssertTrue(
            listAfterMove.summary.contains("300,150,700,450"),
            "Native canvas drag must sync updated picture bounds back to canvasWindows: \(listAfterMove.summary)"
        )
        XCTAssertTrue(session.buildVisibleOverlayContext().contains("300,150,700,450"))

        // 3. Native close button closes Canvas A -> removed from canvasWindows & canonical storage.
        _ = state.closeFloatingCanvas(id: "a")
        XCTAssertFalse(session.canvasWindows.listCanvases().contains(where: { $0.id == "a" }))
        let listAfterClose = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("canvas.list", pictureBounds: pictureBounds)
        )
        XCTAssertFalse(listAfterClose.summary.contains("Board A"), "Closed canvas must disappear from canvas.list: \(listAfterClose.summary)")

        // 4. Closing a canvas literally named `"all"` must close ONLY `"all"` and preserve other canvases.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id all title "All Board" 100,100,400,320"#, pictureBounds: pictureBounds)
        )
        session.syncCanvasWindowsToAppState()
        XCTAssertTrue(state.floatingCanvases.contains(where: { $0.id == "all" }))
        XCTAssertTrue(state.floatingCanvases.contains(where: { $0.id == "b" }))

        _ = state.closeFloatingCanvas(id: "all")
        XCTAssertFalse(state.floatingCanvases.contains(where: { $0.id == "all" }))
        XCTAssertFalse(session.canvasWindows.listCanvases().contains(where: { $0.id == "all" }))
        XCTAssertTrue(state.floatingCanvases.contains(where: { $0.id == "b" }), "Closing canvas id 'all' must not close other canvases")
        XCTAssertTrue(session.canvasWindows.listCanvases().contains(where: { $0.id == "b" }))

        // 5. Dragging Canvas B across displays updates BOTH `displayID` and picture-space `frame`,
        //    and migrates Canvas B's ink strokes & `ink text1` to the destination display & remapped frame.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen yellow 5 720,175 820,250", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 yellow 18 720,175:Moved Ink", pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: 401).filter { $0.targetCanvasID == "b" }.count, 1)
        XCTAssertEqual(session.inkLayer.texts(forDisplay: 401).filter { $0.targetCanvasID == "b" }.count, 1)

        let display1 = DisplayDescriptor(
            displayID: 401,
            bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            isMain: true,
            name: "Main"
        )
        let display2 = DisplayDescriptor(
            displayID: 402,
            bounds: CGRect(x: 2560, y: 0, width: 1056, height: 600),
            backingScaleFactor: 1.0,
            isMain: false,
            name: "Secondary"
        )
        session.onlineDisplaysProvider = { [display1, display2] }
        state.moveFloatingCanvas(id: "b", toScreenRect: CGRect(x: 2660, y: 120, width: 400, height: 300))

        let movedB = try XCTUnwrap(session.canvasWindows.listCanvases().first(where: { $0.id == "b" }))
        XCTAssertEqual(movedB.displayID, 402, "Cross-display drag must update canvas displayID to destination display")
        XCTAssertEqual(movedB.frame.minX, 100, accuracy: 1.0, "Picture X must be relative to destination display origin (2660 - 2560 = 100)")
        XCTAssertEqual(movedB.frame.minY, 120, accuracy: 1.0)
        XCTAssertEqual(movedB.frame.width, 400, accuracy: 1.0)
        XCTAssertEqual(movedB.frame.height, 300, accuracy: 1.0)

        // Verify Canvas B's ink strokes & `ink text1` migrated from Display 401 to Display 402 with remapped coordinates.
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: 401).filter { $0.targetCanvasID == "b" }.isEmpty)
        XCTAssertTrue(session.inkLayer.texts(forDisplay: 401).filter { $0.targetCanvasID == "b" }.isEmpty)
        let migratedStroke = try XCTUnwrap(session.inkLayer.strokes(forDisplay: 402).first(where: { $0.targetCanvasID == "b" }))
        let migratedText = try XCTUnwrap(session.inkLayer.texts(forDisplay: 402).first(where: { $0.targetCanvasID == "b" }))
        // Original Canvas B was (620,100,400x300) and point (720,175) was at (+100,+75) -> in new frame (100,120,400x300) -> (200,195).
        XCTAssertEqual(migratedStroke.points[0].x, 200, accuracy: 1.0)
        XCTAssertEqual(migratedStroke.points[0].y, 195, accuracy: 1.0)
        XCTAssertEqual(migratedText.anchor.x, 200, accuracy: 1.0)
        XCTAssertEqual(migratedText.anchor.y, 195, accuracy: 1.0)

        // Switching active display to Display 402 projects the migrated ink attached to Canvas B.
        session.drawingOverlay.setActiveDisplay(402)
        session.inkLayer.setActiveDisplay(402)
        session.canvasWindows.setActiveDisplay(402)
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.shapes(forCanvas: "b").filter { $0.kind == .pen }.count, 1)
        XCTAssertEqual(state.labels(forCanvas: "b").filter { $0.text == "Moved Ink" }.count, 1)
    }

    // MARK: - 10. P1-6: Safe Canvas Coordinate Validation & Non-Trapping Summary Formatting

    func testCanvasBoundsValidationRejectsExtremeDoublesAndFormattedSummaryNeverTraps() throws {
        // Text syntax parser rejects out-of-picture / extreme x2,y2 values cleanly.
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id bad title "Bad" 100,100,1e300,1e300"#,
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(
                #"canvas open id oob title "OOB" 100,100,2000,900"#,
                pictureBounds: pictureBounds
            )
        )

        // JSON `appAction` parser rejects out-of-picture / extreme coordinates cleanly.
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"canvas","operation":"open","id":"bad","x1":0,"y1":0,"x2":1e300,"y2":1e300}"#.utf8),
                pictureBounds: pictureBounds
            )
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(
                Data(#"{"command":"canvas","operation":"open","id":"oob","x1":10,"y1":10,"x2":1500,"y2":800}"#.utf8),
                pictureBounds: pictureBounds
            )
        )

        // Direct `DesktopCanvasWindows.handle` rejects non-finite / out-of-picture coordinates.
        let windows = DesktopCanvasWindows(pictureSize: CGSize(width: 1280, height: 720))
        XCTAssertThrowsError(
            try windows.handle(command: SkydiveAppEvent.Command(
                kind: .canvas,
                placement: SkydiveAppEvent.Placement(canvasID: "bad", x1: 0, y1: 0, x2: 1e300, y2: 1e300),
                canvasOperation: .open
            ))
        )

        // `formattedSummary(for:)` clamps extreme/non-finite CGRects safely without integer overflow traps.
        let extremeCanvas = DesktopCanvasWindows.Canvas(
            id: "extreme",
            title: "Extreme",
            frame: CGRect(x: 1e300, y: -1e300, width: .infinity, height: .nan),
            isFocused: true
        )
        let summary = DesktopCanvasWindows.formattedSummary(for: extremeCanvas)
        XCTAssertTrue(summary.contains("extreme [focused] \"Extreme\""))
    }

    // MARK: - Drawing interruption and voice handoff

    @MainActor
    private func sendVoice(
        _ text: String, to session: DesktopSession, via transport: Issue64MockTransport
    ) async throws -> String {
        let count = await transport.sentMessages.count
        session.dispatchEventForTesting(.userTranscript(text, isFinal: true))
        let sent = await waitUntil { await transport.sentMessages.count == count + 1 }
        XCTAssertTrue(sent, "Expected a new voice request")
        let messages = await transport.sentMessages
        return try XCTUnwrap(messages.dropFirst(count).first?.text)
    }

    @MainActor
    func testVoiceBargeInAfterPenDownStartsIndependentStroke() async throws {
        let (_, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        // A short correction in Mandarin depends on the subject of the original request.
        let goal = "\u{753B}\u{4E00}\u{6735}\u{82B1}"
        let correction = "\u{6539}\u{6210}\u{84DD}\u{8272}"
        _ = try await sendVoice(goal, to: session, via: transport)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen down green 3 204,359\n"))
        let down = await waitUntil { session.inkLayer.activeTool == .pen }
        XCTAssertTrue(down)

        // Under v2.1, physical interrupt ends the active drawing turn before the next voice request starts.
        session.interrupt(playCue: false)
        let header = try await sendVoice(correction, to: session, via: transport)
        XCTAssertTrue(header.contains("Original request (already started, do not replay completed steps): \"\(goal)\""))
        XCTAssertTrue(header.contains("User request:\n\(correction)"))
        XCTAssertNil(session.inkLayer.activeTool)
        XCTAssertNil(session.inkLayer.activeStrokeID)
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertFalse(header.contains("[Earlier unexecuted voice]"))
        XCTAssertTrue(header.contains("ink pen down"))
        XCTAssertTrue(session.inkLayer.strokes.isEmpty)
        XCTAssertTrue(header.contains("Drawing paused. No ink was retained. Restart tools with absolute coordinates."))
        XCTAssertFalse(header.contains("Ink is preserved"))

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen down blue 5 651,304\nink pen up 653,472\n"))
        let committed = await waitUntil { !session.inkLayer.strokes.isEmpty }
        XCTAssertTrue(committed)
        XCTAssertNil(session.inkLayer.activeTool)
        XCTAssertEqual(session.inkLayer.strokes.map(\.points), [[CGPoint(x: 651, y: 304), CGPoint(x: 653, y: 472)]])
        session.interrupt(playCue: false)
    }

    @MainActor
    func testSuccessfulVisualCommandsPreventVoiceReplayWithoutInvalidatingExternalFocus() async throws {
        let (_, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        _ = try await sendVoice("Draw a scene", to: session, via: transport)
        let commands = [
            "canvas open id board 100,100,600,450",
            "ink pen blue 3 120,120 150,160",
            "polyline 150,170 180,185 200,190 red width 3",
            "circle 250,250,25 blue",
            "rect 100,120,180,160 green",
            "box 120,140,200,180 red",
            "fill 130,150,190,170 blue",
            "line 120,120,200,200 green",
            "arc 180,180,40,0,90 red",
            "platter 100,100,300,200 tint black",
            "label 120,130 white : Note",
            "clear"
        ]
        var records: [ToolExecutionRecord] = []
        session.onToolExecuted = { records.append($0) }
        for (index, line) in commands.enumerated() {
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(line + "\n"))
            let executed = await waitUntil { records.count == index + 1 }
            guard executed, let record = records.last else { return XCTFail("Not executed: \(line)") }
            XCTAssertTrue(record.ok, "\(line): \(record.error ?? "")")
            session.interrupt(playCue: false)
            let header = try await sendVoice("Add detail \(index)", to: session, via: transport)
            XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, line)
            XCTAssertFalse(header.contains("[Earlier unexecuted voice]"), line)
            XCTAssertTrue(header.contains("Visual commands applied: 1 (latest: \(record.name)"), line)
            XCTAssertFalse(header.contains("Drawing paused."), line)
            XCTAssertFalse(header.contains("Prior actions:") || header.contains("Interrupted prior turn executed:"), line)
            XCTAssertEqual(session.lastExternalActionAt, 0, line)
        }
        session.interrupt(playCue: false)
    }

    @MainActor
    func testWaitAndRejectedLiftStillCoalesceUnexecutedVoice() async throws {
        for (line, success) in [("sleep 800", true), ("ink pen up", false)] {
            let (_, session, transport, cleanup) = makeSession()
            defer { cleanup() }
            session.monotonicNowProvider = { 1_000 }
            _ = try await sendVoice("Draw a flower", to: session, via: transport)
            var result: ToolExecutionRecord?
            session.onToolExecuted = { result = $0 }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(line + "\n"))
            let executed = await waitUntil { result != nil }
            XCTAssertTrue(executed)
            XCTAssertEqual(result?.ok, success)
            if !success {
                let error = try XCTUnwrap(result?.error)
                XCTAssertTrue(error.contains("No active ink stroke to lift."))
                XCTAssertFalse(error.contains("Use up or up X,Y."))
            }
            session.dispatchEventForTesting(.userTranscript("Make it blue", isFinal: true))
            await session.awaitVoiceRouterDrainForTesting()
            session.dispatchEventForTesting(.responseDone)
            let drained = await waitUntil { await transport.sentMessages.count == 2 }
            XCTAssertTrue(drained)
            let header = await transport.sentMessages[1].text
            XCTAssertTrue(header.contains("Draw a flower") && header.contains("Make it blue"), header)
            XCTAssertFalse(header.contains("Interrupted drawing:"))
            session.interrupt(playCue: false)
        }
    }

    @MainActor
    func testIncompleteResponseKeepsGestureUntilTurnFailureAndReportsPauseOnce() async throws {
        let (state, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        session.submitTextPrompt("Draw a line")
        let started = await waitUntil { await transport.sentMessages.count == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen down blue 4 100,150\nink pen move 120,150\n"))
        session.dispatchEventForTesting(.responseIncomplete)
        let continued = await waitUntil { await transport.sentMessages.count == 2 }
        XCTAssertTrue(continued)
        XCTAssertEqual(session.inkLayer.activeTool, .pen)
        XCTAssertTrue(session.inkLayer.strokes.isEmpty)

        session.dispatchEventForTesting(.error("Failed continuation"))
        XCTAssertNil(session.inkLayer.activeTool)
        XCTAssertEqual(session.inkLayer.strokes.count, 1)
        XCTAssertEqual(state.drawnShapes.filter { $0.kind == .pen }.count, 1)
        session.submitTextPrompt("Continue")
        let resumed = await waitUntil { await transport.sentMessages.count == 3 }
        XCTAssertTrue(resumed)
        // The response, not just sending its input, commits the handoff to history.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let completed = await waitUntil { state.phase == .idle }
        XCTAssertTrue(completed)
        session.submitTextPrompt("New request")
        let next = await waitUntil { await transport.sentMessages.count == 4 }
        guard next else { return XCTFail("Expected the next request after recovery") }
        let messages = await transport.sentMessages
        XCTAssertTrue(messages[2].text.contains("Drawing paused. Ink is preserved. Restart tools with absolute coordinates."))
        XCTAssertFalse(messages[3].text.contains("Drawing paused."))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testInterruptingContinuationDoesNotResendAlreadyCommittedHandoff() async throws {
        let (_, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        _ = try await sendVoice("Draw a flower", to: session, via: transport)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("circle 200,200,20 red id flower\n"))
        let drawn = await waitUntil { !session.drawingOverlay.allDrawings().isEmpty }
        XCTAssertTrue(drawn)
        session.interrupt(playCue: false)
        let second = try await sendVoice("Make it blue", to: session, via: transport)
        XCTAssertTrue(second.contains("Interrupted drawing:"))
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 800\n"))
        session.dispatchEventForTesting(.responseDone)
        let continuing = await waitUntil { await transport.sentMessages.count == 3 }
        XCTAssertTrue(continuing)
        session.interrupt(playCue: false)
        let third = try await sendVoice("Use a thicker outline", to: session, via: transport)
        XCTAssertFalse(third.contains("Interrupted drawing:"))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testNormalStopWithOpenPenDoesNotLeakDrawingNotice() async throws {
        let (state, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        _ = try await sendVoice("Draw a line", to: session, via: transport)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen down blue 3 20,40 60,80\nstop\n"))
        session.dispatchEventForTesting(.responseDone)
        let finished = await waitUntil { state.phase == .idle && session.inkLayer.strokes.count == 1 }
        XCTAssertTrue(finished)
        XCTAssertNil(session.inkLayer.activeTool)
        let next = try await sendVoice("What time is it?", to: session, via: transport)
        XCTAssertFalse(next.contains("Interrupted drawing:"))
        XCTAssertFalse(next.contains("Drawing paused."))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testAbortedBatchReportsPostCancellationToolStateOnlyToRetry() async throws {
        let (state, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        _ = try await sendVoice("Draw two lines", to: session, via: transport)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen2 down green 3 20,30 40,50\nink pen up\n"))
        session.dispatchEventForTesting(.responseDone)
        let retried = await waitUntil { await transport.sentMessages.count == 2 }
        guard retried else { return XCTFail("Expected a recovery request") }
        let retry = await transport.sentMessages[1].text
        XCTAssertTrue(retry.contains("No ink tool remains active."))
        XCTAssertFalse(retry.contains("the active ink tool is pen2"))
        XCTAssertTrue(retry.contains("Ink is preserved."))
        XCTAssertNil(session.inkLayer.activeTool)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let finished = await waitUntil { state.phase == .idle }
        XCTAssertTrue(finished)
        let next = try await sendVoice("New request", to: session, via: transport)
        XCTAssertFalse(next.contains("Interrupted drawing:"))
        XCTAssertFalse(next.contains("Drawing paused."))
        session.interrupt(playCue: false)
    }

    @MainActor
    func testFreshDrawingReplacesUnconfirmedHandoffInsteadOfAppending() async throws {
        let (_, session, transport, cleanup) = makeSession()
        defer { cleanup() }
        _ = try await sendVoice("Draw a flower", to: session, via: transport)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink pen down green 2 20,30\n"))
        let down = await waitUntil { session.inkLayer.activeTool == .pen }
        XCTAssertTrue(down)
        session.interrupt(playCue: false)
        let second = try await sendVoice("Draw a house", to: session, via: transport)
        XCTAssertTrue(second.contains("Draw a flower"))
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("box 50,50,150,150 red id house\n"))
        let drawn = await waitUntil { !session.drawingOverlay.allDrawings().isEmpty }
        XCTAssertTrue(drawn)
        session.interrupt(playCue: false)
        let third = try await sendVoice("Change the color", to: session, via: transport)
        XCTAssertTrue(third.contains("Draw a house"))
        XCTAssertTrue(third.contains("box id house"))
        XCTAssertEqual(third.components(separatedBy: "Visual commands applied:").count, 2)
        XCTAssertFalse(third.contains("Draw a flower"))
        XCTAssertFalse(third.contains("Drawing paused."))
        XCTAssertFalse(third.contains("[Earlier unexecuted voice]"))
        session.interrupt(playCue: false)
    }

    // MARK: - 11. P2: Interrupted Unclosed `ink pen down` Does Not Leak Into Next Turn

    @MainActor
    func testInterruptedUnclosedInkPenDoesNotLeakContinuationIntoNextTurn() async throws {
        let (state, session, transport, cleanup) = makeSession()
        defer { cleanup() }

        // Turn 1 leaves an unclosed `ink pen down` and is then interrupted by the user.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen down pink 5 300,200", pictureBounds: pictureBounds)
        )
        XCTAssertEqual(session.inkLayer.activeTool, .pen)

        session.interrupt(playCue: false)
        XCTAssertNil(session.inkLayer.activeTool, "Interrupt must clear dangling unclosed ink activeTool state")

        // Start a new turn: an interrupted generation no longer has an execution permit.
        session.submitTextPrompt("Fresh reply")
        let started = await waitUntil { await transport.sentMessages.count == 1 }
        XCTAssertTrue(started)
        // Turn 2 emits only a terminal `ink text1` (no `stop`) -> must finish cleanly in 1 turn (0 continuations).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 cyan 20 400,200:Fresh reply\n"))
        session.dispatchEventForTesting(.responseDone)

        let rendered = await waitUntil {
            await MainActor.run { state.floatingLabels.contains(where: { $0.text == "Fresh reply" }) }
        }
        XCTAssertTrue(rendered)
        try await Task.sleep(nanoseconds: 80_000_000)
        let sentCount = await transport.sentMessages.count
        XCTAssertEqual(sentCount, 1, "Interrupted prior turn's unclosed ink pen must not force continuation on next turn")
    }
}
