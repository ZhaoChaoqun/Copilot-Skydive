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
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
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
            header.contains("Active canvases (hidden from screenshot; draw inside bounds):"),
            "Tier-2 header must surface active hidden floating canvases: \(header)"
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
}
