import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CopilotSkydive

/// Regression tests covering all fixes from the 9-turn live voice audit:
/// 1. 5 overlay / canvas / ink sync gaps + color / fill opacity
/// 2. Batch-end `sleep`/`wait` fresh capture + generic app-agnostic `EarlyExitWaitDetector`
/// 3. Multi-line CJK answer pill measurement buffer
/// 4. Strict `move`/`click` decoupling, System Prompt hygiene, and barge-in `turn.end`
final class LiveAuditFixesTests: XCTestCase {

    // MARK: - Helpers

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Value

        init(_ value: Value) {
            self._value = value
        }

        var value: Value {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }

        @discardableResult
        func mutate<R>(_ body: (inout Value) -> R) -> R {
            lock.withLock { body(&_value) }
        }
    }

    private func makeFrame(
        imageWidth: Int = 1280,
        imageHeight: Int = 800,
        screenWidth: Double = 1920,
        screenHeight: Double = 1200,
        markerByte: UInt8 = 0xAA
    ) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let img = ctx.makeImage() else {
            throw NSError(domain: "LiveAuditFixesTests", code: 1)
        }
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        let jpeg = Data([0xFF, 0xD8, markerByte, 0xFF, 0xD9])
        return CapturedFrame(
            cgImage: img,
            jpegData: jpeg,
            geometry: geometry,
            thumbnail: [UInt8](repeating: markerByte, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return await condition()
    }

    private actor StubTransport: RealtimeTransport {
        private var handler: (@Sendable (RealtimeEvent) -> Void)?
        private var isConnected = true
        private(set) var sentBatches: [(text: String, images: [ScreenImageAttachment])] = []

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
            self.handler = handler
        }
        func connect() async throws { isConnected = true }
        func disconnect() async { isConnected = false }
        func connected() async -> Bool { isConnected }
        func appendAudioPCM16(_ pcmData: Data) async {}
        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
            sentBatches.append((text, images))
        }
        func sendUserText(
            _ text: String,
            attachedImages: [ScreenImageAttachment],
            triggerResponse: Bool
        ) async throws {
            sentBatches.append((text, attachedImages))
        }
        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func createResponse() async throws {}
        func cancelResponse() async {}
    }

    // MARK: - 1. Overlay / Canvas / Ink Sync & Color Distinctness

    @MainActor
    func testOverlayCanvasInkSyncFixesAllFiveGapsAndColors() async throws {
        let state = AppState()
        let frame = try makeFrame(
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1920,
            screenHeight: 1200
        )
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        // Seed coordinate space (`1280x800` picture -> `1920x1200` screen => scale 1.5x).
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // 1a. `label` (previously dropped because `d.points.first` was empty while anchor lived in `d.rect.origin`)
        let labelCmd = try DesktopCommandSyntax.parseCommandLine(
            #"label 160,120 white style title2 font "Helvetica" emphasized id banner : 你好 Skydive"#,
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(labelCmd)

        // 1b. `line` (previously dropped because `d.startPoint`/`d.endPoint` were ignored in favor of `d.points`)
        let lineCmd = try DesktopCommandSyntax.parseCommandLine(
            "line 100,100,300,200 green width 4 id stem",
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(lineCmd)

        // 1c. `platter` tint (previously dropped because sync read `d.fillColor` instead of `d.tintColor`)
        let platterCmd = try DesktopCommandSyntax.parseCommandLine(
            "platter 100,100,500,300 tint black radius 16 id card",
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(platterCmd)

        // 1d. `circle` fill opacity & `fill` opacity + distinct `pink` vs `magenta`
        let pinkCircleCmd = try DesktopCommandSyntax.parseCommandLine(
            "circle 400,300,40 fill pink stroke magenta id petal",
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(pinkCircleCmd)

        let fillRectCmd = try DesktopCommandSyntax.parseCommandLine(
            "fill 50,50,150,150 yellow id swatch",
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(fillRectCmd)

        // 1e. `canvas` coordinate scaling (picture 200,100..600,400 -> screen 300,150 size 600x450)
        let canvasCmd = try DesktopCommandSyntax.parseCommandLine(
            #"canvas open id sketch title "Sketch" 200,100,600,400"#,
            pictureBounds: bounds
        )
        _ = try await session.executeCommandForTesting(canvasCmd)

        // 1f. `ink bg`, `ink pen`, and `ink text1` with fontSize
        let bgCmd = try DesktopCommandSyntax.parseCommandLine("bg on white", pictureBounds: bounds)
        let penCmd = try DesktopCommandSyntax.parseCommandLine("pen red 5 240,160 320,220 420,200", pictureBounds: bounds)
        let text1Cmd = try DesktopCommandSyntax.parseCommandLine("text1 black 26 260,340:画布笔记", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(bgCmd)
        _ = try await session.executeCommandForTesting(penCmd)
        _ = try await session.executeCommandForTesting(text1Cmd)

        // Allow MainActor sync tasks to settle.
        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.id == "banner" })
                    && state.drawnShapes.contains(where: { $0.shapeID == "stem" })
                    && state.glassPlatters.contains(where: { $0.id == "card" })
                    && state.floatingCanvases.contains(where: { $0.id == "sketch" })
                    && state.inkBackgroundOn
                    && state.floatingLabels.contains(where: { $0.id.hasPrefix("ink_text_") })
            }
        }
        XCTAssertTrue(synced, "All overlay, canvas, and ink elements must sync to AppState")

        // Verify label fields
        let banner = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "banner" }))
        XCTAssertEqual(banner.text, "你好 Skydive")
        XCTAssertEqual(banner.x, 160.0 / 1280.0, accuracy: 0.001)
        XCTAssertEqual(banner.y, 120.0 / 800.0, accuracy: 0.001)
        XCTAssertEqual(banner.color, "white")
        XCTAssertEqual(banner.fontName, "Helvetica")
        XCTAssertTrue(banner.anchorTopLeft)

        // Verify line endpoints scaled by 1.5x
        let stem = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "stem" }))
        XCTAssertEqual(stem.kind, .line)
        XCTAssertEqual(stem.startPoint?.x ?? -1, 150.0, accuracy: 0.5)
        XCTAssertEqual(stem.startPoint?.y ?? -1, 150.0, accuracy: 0.5)
        XCTAssertEqual(stem.endPoint?.x ?? -1, 450.0, accuracy: 0.5)
        XCTAssertEqual(stem.endPoint?.y ?? -1, 300.0, accuracy: 0.5)

        // Verify platter tint
        let card = try XCTUnwrap(state.glassPlatters.first(where: { $0.id == "card" }))
        XCTAssertEqual(card.tint, DrawnShapeColor.parse("black"))

        // Verify circle fillOpacity & pink != magenta
        let petal = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "petal" }))
        XCTAssertEqual(petal.fillOpacity, 0.55, accuracy: 0.01)
        XCTAssertNotEqual(DrawnShapeColor.parse("pink"), DrawnShapeColor.parse("magenta"))
        XCTAssertEqual(petal.fillColor, DrawnShapeColor.parse("pink"))
        XCTAssertEqual(petal.color, DrawnShapeColor.parse("magenta"))

        // Verify fill rect opacity
        let swatch = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "swatch" }))
        XCTAssertEqual(swatch.fillOpacity, 0.85, accuracy: 0.01)

        // Verify canvas screen rect scaled 1.5x from picture pixels
        let sketch = try XCTUnwrap(state.floatingCanvases.first(where: { $0.id == "sketch" }))
        XCTAssertEqual(sketch.screenRect.origin.x, 300.0, accuracy: 0.5)
        XCTAssertEqual(sketch.screenRect.origin.y, 150.0, accuracy: 0.5)
        XCTAssertEqual(sketch.screenRect.width, 600.0, accuracy: 0.5)
        XCTAssertEqual(sketch.screenRect.height, 450.0, accuracy: 0.5)

        // Verify ink bg targets active `sketch` canvas, ink stroke & text1 synced with fontSize
        XCTAssertTrue(state.inkBackgroundOn)
        XCTAssertEqual(state.inkBackgroundColor, DrawnShapeColor.parse("white"))
        XCTAssertEqual(state.inkBackgroundCanvasID, "sketch")

        let inkStroke = try XCTUnwrap(state.drawnShapes.first(where: { ($0.shapeID ?? "").hasPrefix("ink_") }))
        XCTAssertEqual(inkStroke.canvasID, "sketch")
        XCTAssertEqual(inkStroke.points?.count, 3)

        let inkText = try XCTUnwrap(state.floatingLabels.first(where: { $0.id.hasPrefix("ink_text_") }))
        XCTAssertEqual(inkText.text, "画布笔记")
        // Picture 1280x800 -> screen 1920x1200 (ptScale = 1.5): 26px -> 39pt
        XCTAssertEqual(inkText.fontSize, 39.0, accuracy: 0.5)
        XCTAssertEqual(inkText.canvasID, "sketch")
        XCTAssertEqual(inkText.backing, .dark)
        XCTAssertEqual(inkText.backgroundColor, "white")

        // Verify a subsequent drawing command does NOT wipe active ink strokes/texts/bg
        let boxCmd = try DesktopCommandSyntax.parseCommandLine("box 10,10,90,90 blue id after_ink", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(boxCmd)
        let preserved = await waitUntil {
            await MainActor.run {
                state.drawnShapes.contains(where: { $0.shapeID == "after_ink" })
                    && state.drawnShapes.contains(where: { ($0.shapeID ?? "").hasPrefix("ink_") })
                    && state.floatingLabels.contains(where: { $0.id.hasPrefix("ink_text_") })
                    && state.inkBackgroundOn
            }
        }
        XCTAssertTrue(preserved, "Drawing sync must preserve active ink strokes, texts, and background")

        // Verify `annotations.clear` resets both overlay drawings and ink layer
        let clearCmd = try DesktopCommandSyntax.parseCommandLine("clear", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(clearCmd)
        let cleared = await waitUntil {
            await MainActor.run {
                state.drawnShapes.isEmpty && state.floatingLabels.isEmpty && !state.inkBackgroundOn
            }
        }
        XCTAssertTrue(cleared, "annotations.clear must clear drawings and reset ink state")
    }

    func testFloatingCanvasWindowAllowsCompact200x100Size() {
        let win = FloatingCanvasWindow(
            id: "mini",
            title: "Mini",
            screenRect: CGRect(x: 100, y: 100, width: 220, height: 120)
        )
        XCTAssertEqual(win.screenRect.width, 220, accuracy: 0.1)
        XCTAssertEqual(win.screenRect.height, 120, accuracy: 0.1)
    }

    // MARK: - 2. Batch-End `sleep` Fresh Capture & Generic Early-Exit Detector

    func testShouldSkipIntermediateCaptureSkipsPreSleepFrame() throws {
        let pressCmd = try DesktopCommandSyntax.parseCommandLine("press enter")
        let sleepCmd = try DesktopCommandSyntax.parseCommandLine("sleep 1200")
        let hardSleepCmd = try DesktopCommandSyntax.parseCommandLine("sleep 1000 hard")
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: pressCmd, next: sleepCmd))
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: pressCmd, next: hardSleepCmd))
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: sleepCmd, next: nil))
    }

    @MainActor
    func testBatchEndingInSleepCapturesFreshPostSleepFrameForContinuation() async throws {
        let initialFrame = try makeFrame(markerByte: 0x11)
        let postSleepFrame = try makeFrame(markerByte: 0x99)
        let captureIndex = LockedBox<Int>(0)
        let sleepObserved = LockedBox<Bool>(false)

        let cfg = EnvConfig(values: [:])
        let transport = StubTransport()
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            let idx = captureIndex.mutate { v -> Int in
                v += 1
                return v
            }
            return idx == 1 ? initialFrame : postSleepFrame
        }
        env.postActionSleep = { _ in
            sleepObserved.value = true
        }
        env.pressKeysAction = { _, _ in true }

        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("打开 Notes")
        let firstSent = await waitUntil { await transport.sentBatches.count == 1 }
        XCTAssertTrue(firstSent)

        // Emit `press enter` followed immediately by `sleep 1000` at the end of the batch.
        session.dispatchEventForTesting(.assistantTextDelta("press enter\nsleep 1000\n"))
        session.dispatchEventForTesting(.responseDone)

        let continuationSent = await waitUntil { await transport.sentBatches.count == 2 }
        XCTAssertTrue(continuationSent, "Continuation turn should fire after press+sleep batch")
        XCTAssertTrue(sleepObserved.value)

        // Only 2 captures total: initial turn frame + fresh post-sleep frame (stale pre-sleep frame skipped!).
        XCTAssertEqual(captureIndex.value, 2, "Pre-sleep capture should be skipped; post-sleep frame must be captured fresh")
        let batches = await transport.sentBatches
        let attached = batches[1].images
        XCTAssertEqual(attached.count, 1)
        XCTAssertEqual(attached[0].jpegData, postSleepFrame.jpegData, "Continuation must receive the post-sleep fresh frame")
    }

    func testEarlyExitWaitDetectorIsGenericForStaticAndContinuousMotionUIs() {
        let baseThumb = [UInt8](repeating: 40, count: 640)
        let newStaticThumb = [UInt8](repeating: 140, count: 640)

        // Case A: No PID switch and no visual change -> never exits early.
        var idle = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        for step in 1...10 {
            let shouldExit = idle.observe(elapsedMs: Double(step * 100), currentPID: 100, currentThumb: baseThumb)
            XCTAssertFalse(shouldExit, "Must not exit early when neither PID nor screen changed")
        }

        // Case B: Static UI app launch (PID switches + screen jumps, then 2 quiet frames -> exits around 400ms).
        var staticApp = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        XCTAssertFalse(staticApp.observe(elapsedMs: 100, currentPID: 100, currentThumb: baseThumb))
        XCTAssertFalse(staticApp.observe(elapsedMs: 200, currentPID: 200, currentThumb: newStaticThumb))
        XCTAssertFalse(staticApp.observe(elapsedMs: 300, currentPID: 200, currentThumb: newStaticThumb))
        XCTAssertTrue(staticApp.observe(elapsedMs: 400, currentPID: 200, currentThumb: newStaticThumb))

        // Case C: Continuous-motion UI (e.g., live camera or video — generic, no app-name logic).
        // Every frame moves by MAD=8 (never <= 2.2), yet stays within steady motion band (<= 18.0).
        var liveMotion = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        XCTAssertFalse(liveMotion.observe(elapsedMs: 100, currentPID: 200, currentThumb: [UInt8](repeating: 120, count: 640)))
        XCTAssertFalse(liveMotion.observe(elapsedMs: 200, currentPID: 200, currentThumb: [UInt8](repeating: 128, count: 640)))
        XCTAssertFalse(liveMotion.observe(elapsedMs: 300, currentPID: 200, currentThumb: [UInt8](repeating: 120, count: 640)))
        XCTAssertFalse(liveMotion.observe(elapsedMs: 400, currentPID: 200, currentThumb: [UInt8](repeating: 128, count: 640)))
        XCTAssertTrue(
            liveMotion.observe(elapsedMs: 500, currentPID: 200, currentThumb: [UInt8](repeating: 120, count: 640)),
            "Continuous-motion foreground app must exit early after 400ms grace + steady motion band"
        )
    }

    // MARK: - 3. Pure Visual Reply (`platter` + `label` / `ink text1`) 1-Turn Completion

    @MainActor
    func testVisualOnlyPlatterLabelAndInkText1FinishInOneTurnWithoutBottomSubtitleBar() async throws {
        actor VisualMockTransport: RealtimeTransport {
            var userTexts: [String] = []
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
                userTexts.append(text)
            }
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
                userTexts.append(text)
            }
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        let state = AppState()
        let transport = VisualMockTransport()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                frontmostApp: { ("Finder", "com.apple.finder", 1010) }
            )
        )

        // 1. `platter` + `label` without `stop` or bare prose finishes in 1 turn and records visual reply text.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        platter 400,120,760,200 tint black radius 16 id reply_bg
        label 416,138 white style body id reply_text : 已定位目标按钮并完成说明。
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if state.glassPlatters.contains(where: { $0.id == "reply_bg" }) &&
                state.floatingLabels.contains(where: { $0.id == "reply_text" }) {
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "reply_bg" }))
        XCTAssertEqual(state.floatingLabels.first(where: { $0.id == "reply_text" })?.text, "已定位目标按钮并完成说明。")
        XCTAssertEqual(state.streamingAnswer, "已定位目标按钮并完成说明。")
        let continuationsAfterPlatter = (await transport.userTexts).count
        XCTAssertEqual(continuationsAfterPlatter, 0, "platter+label visual reply must finish cleanly in 1 turn without continuation")

        // 2. `ink text1` without `stop` also finishes in 1 turn and updates streamingAnswer record.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 cyan 24 640,360:Done!\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if state.floatingLabels.contains(where: { $0.text == "Done!" }) { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Done!" }))
        XCTAssertEqual(state.streamingAnswer, "Done!")
        let continuationsAfterInkText = (await transport.userTexts).count
        XCTAssertEqual(continuationsAfterInkText, 0, "ink text1 visual reply must finish cleanly in 1 turn without continuation")
    }

    // MARK: - 4. Strict `move`/`click` Decoupling, Prompt Hygiene & Barge-In `turn.end`

    func testClickStrictlyRejectsCoordinatesInReplyAndAppActionJSON() throws {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // Valid coordinate-free click variants
        let c1 = try DesktopCommandSyntax.parseCommandLine("click", pictureBounds: bounds)
        XCTAssertEqual(c1.kind, .click)
        XCTAssertNil(c1.point)
        XCTAssertEqual(c1.button, .left)
        XCTAssertEqual(c1.clickCount, 1)

        let c2 = try DesktopCommandSyntax.parseCommandLine("click right 2", pictureBounds: bounds)
        XCTAssertEqual(c2.kind, .click)
        XCTAssertNil(c2.point)
        XCTAssertEqual(c2.button, .right)
        XCTAssertEqual(c2.clickCount, 2)

        // Invalid coordinate-bearing click variants must fail with clear `move X,Y then click` hint
        for badLine in ["click 400,300", "click left 400,300", "click right 400,300 2"] {
            XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(badLine, pictureBounds: bounds)) { err in
                XCTAssertTrue(err.localizedDescription.contains("move X,Y then click"), "Unexpected error for '\(badLine)': \(err)")
            }
        }

        // JSON `appAction` click with coordinates must also be rejected
        let badJSON = Data(#"{"command":"click","button":"left","point":{"x":400,"y":300}}"#.utf8)
        XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionJSON(badJSON, pictureBounds: bounds)) { err in
            XCTAssertTrue(err.localizedDescription.contains("move X,Y then click"), "Unexpected JSON error: \(err)")
        }
    }

    func testSystemPromptEnforcesDecoupledClickPureActionTurnsAndInkToolGuidance() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                pictureWidth: 1280,
                pictureHeight: 800
            )
        )
        XCTAssertFalse(prompt.contains("click [left|right|middle] [X,Y]"), "Prompt must not advertise coordinates on click")
        XCTAssertTrue(prompt.contains("always move X,Y then click"))
        XCTAssertTrue(prompt.contains("auto-fading bottom narration capsule"))
        XCTAssertTrue(prompt.contains("freehand sketches and drawings"))
    }

    func testSystemPromptDisambiguatesStopContractAndKeystrokePacing() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .reply,
                pictureWidth: 1280,
                pictureHeight: 800
            )
        )
        XCTAssertFalse(
            prompt.lowercased().contains("stop for a fresh screenshot"),
            "Prompt must not use ambiguous 'stop for a fresh screenshot' phrasing that collides with literal `stop`"
        )
        XCTAssertTrue(prompt.contains("app launch/inspect"))
        XCTAssertTrue(prompt.contains("NEVER emit `stop`"))
        XCTAssertTrue(prompt.contains("MUST end with `stop`"))
        XCTAssertFalse(prompt.contains("1–4"))
        XCTAssertFalse(prompt.contains("6–10"))
        XCTAssertTrue(prompt.contains("outcomes are predictable from the current screenshot"))
        XCTAssertTrue(prompt.contains("batch aggressively during continuous keyboard-driven tasks"))
        XCTAssertTrue(prompt.contains("unseen UI state"))
        XCTAssertTrue(prompt.contains("app/dialog/modal/irreversible boundary"))
        XCTAssertTrue(prompt.contains("high outcome uncertainty"))
        XCTAssertTrue(prompt.contains("~25ms"))
        XCTAssertTrue(prompt.contains("~30ms"))
        XCTAssertTrue(prompt.contains("Do NOT insert mechanical `sleep`"))

        // High-value few-shot examples remain intact
        XCTAssertTrue(prompt.contains("hotkey spotlight"))
        XCTAssertTrue(prompt.contains("box 400,200,560,248 red id target"))
        XCTAssertTrue(prompt.contains("ink text1 cyan"))
        XCTAssertTrue(prompt.contains("X,Y:TEXT"))

        // `.appAction` (`skydive_v1`) carries matching binary stop continuation and pacing rules
        let appActionPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .appAction,
                pictureWidth: 1280,
                pictureHeight: 800
            )
        )
        XCTAssertTrue(appActionPrompt.contains(#"omit `{"command":"stop"}`"#))
        XCTAssertTrue(appActionPrompt.contains(#"include `{"command":"stop"}`"#))
        XCTAssertTrue(appActionPrompt.contains("app launch/inspect"))
        XCTAssertFalse(appActionPrompt.contains("1–4"))
        XCTAssertFalse(appActionPrompt.contains("6–10"))
        XCTAssertTrue(appActionPrompt.contains("outcomes are predictable from the current screenshot"))
        XCTAssertTrue(appActionPrompt.contains("batch aggressively during continuous keyboard-driven tasks"))
        XCTAssertTrue(appActionPrompt.contains("unseen UI state"))
        XCTAssertTrue(appActionPrompt.contains("app/dialog/modal/irreversible boundary"))
        XCTAssertTrue(appActionPrompt.contains("high outcome uncertainty"))
        XCTAssertTrue(appActionPrompt.contains("~25ms"))
        XCTAssertTrue(appActionPrompt.contains("~30ms"))
        XCTAssertTrue(appActionPrompt.contains("Do NOT insert mechanical `sleep`"))
    }

    @MainActor
    func testBargeInSubmitPromptEmitsInterruptedTurnEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-bargein-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsFile = tmpDir.appendingPathComponent("events.jsonl")
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsFile
        )
        let frame = try makeFrame()
        let transport = StubTransport()
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {}
        )

        // Start turn 1 (leaves turn active waiting for model response).
        session.submitTextPrompt("第一轮问题")
        let turn1Sent = await waitUntil { await transport.sentBatches.count == 1 }
        XCTAssertTrue(turn1Sent)

        // Barge-in with turn 2 before turn 1 completes.
        session.submitTextPrompt("第二轮打断")
        let turn2Sent = await waitUntil { await transport.sentBatches.count == 2 }
        XCTAssertTrue(turn2Sent)

        telemetry.flush()
        let content = try String(contentsOf: eventsFile, encoding: .utf8)
        let records: [[String: Any]] = content
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        let turnEnd = records.first { ($0["name"] as? String) == "turn.end" }
        XCTAssertNotNil(turnEnd, "Barge-in must emit turn.end for the interrupted turn")
        XCTAssertEqual(turnEnd?["turn"] as? Int, 1)
        XCTAssertEqual(turnEnd?["status"] as? String, "interrupted")
        XCTAssertEqual(turnEnd?["interrupted"] as? Bool, true)
    }

    // MARK: - 5. Native `ink text1` Fit-Content Pill Replies & `ink bg on/off`

    func testInkText1AutoPillDefaultCustomBgColorAndBgOff() throws {
        let ink = InkLayer(pictureSize: CGSize(width: 1280, height: 800))

        // Backwards compatibility: `background.isOn` starts false until `bg on` is called,
        // while `text1` gets an automatic fit-content pill background by default.
        XCTAssertFalse(ink.background.isOn)
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 400, y: 200)],
            text: "Default Pill"
        ))
        XCTAssertEqual(ink.texts.count, 1)
        XCTAssertTrue(ink.texts[0].backgroundEnabled)
        XCTAssertEqual(ink.texts[0].backgroundColor, "black")

        // Dark text without explicit `bg on <color>` gets an auto-contrasting light pill.
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "black",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 400, y: 240)],
            text: "Dark Text"
        ))
        XCTAssertTrue(ink.texts[1].backgroundEnabled)
        XCTAssertEqual(ink.texts[1].backgroundColor, "white")

        // `bg on blue` applies custom pill tint to subsequent `text1` without mutating earlier entries.
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .on, color: "blue"))
        XCTAssertTrue(ink.background.isOn)
        XCTAssertEqual(ink.background.color, "blue")
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 28,
            points: [SkydiveAppEvent.Point(x: 400, y: 280)],
            text: "Blue Pill"
        ))
        XCTAssertEqual(ink.texts[0].backgroundColor, "black")
        XCTAssertTrue(ink.texts[2].backgroundEnabled)
        XCTAssertEqual(ink.texts[2].backgroundColor, "blue")

        // `bg off` disables automatic pill backgrounds for subsequent `text1` entries only.
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .off))
        XCTAssertFalse(ink.background.isOn)
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "cyan",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 400, y: 320)],
            text: "Borderless"
        ))
        XCTAssertFalse(ink.texts[3].backgroundEnabled)
        XCTAssertNil(ink.texts[3].backgroundColor)
        XCTAssertTrue(ink.texts[2].backgroundEnabled)
        XCTAssertEqual(ink.texts[2].backgroundColor, "blue")

        // `bg on` (no color) re-enables pill backgrounds with default contrast.
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .on))
        XCTAssertTrue(ink.background.isOn)
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 400, y: 360)],
            text: "Back On"
        ))
        XCTAssertTrue(ink.texts[4].backgroundEnabled)
        XCTAssertEqual(ink.texts[4].backgroundColor, "black")

        // `reset()` clears `bgExplicitlyOff` so default auto-pill behavior is restored.
        _ = try ink.execute(InkCommand(tool: .bg, gesture: .off))
        ink.reset()
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 400, y: 200)],
            text: "Fresh"
        ))
        XCTAssertTrue(ink.texts[0].backgroundEnabled)
        XCTAssertEqual(ink.texts[0].backgroundColor, "black")
    }

    @MainActor
    func testDesktopSessionSyncInkText1MapsPillBackingCustomColorAndClearReplace() async throws {
        let state = AppState()
        let frame = try makeFrame(
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1512,
            screenHeight: 982
        )
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // 1. Default `ink text1` -> `.dark` pill with `"black"` background
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 400,200:Default Pill", pictureBounds: bounds)
        )
        // 2. `ink bg on blue` + enlarged `ink text1` -> `.dark` pill with `"blue"` background and 48pt font
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg on blue", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 48 400,280:Big Blue", pictureBounds: bounds)
        )
        // 3. `ink bg off` + `ink text1` -> borderless `.off`
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg off", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 cyan 24 400,360:Borderless", pictureBounds: bounds)
        )
        // 4. Regular `label` stays borderless `.off`
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 400,440 white style body id diagram_lbl : Diagram", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Default Pill" })
                    && state.floatingLabels.contains(where: { $0.text == "Big Blue" })
                    && state.floatingLabels.contains(where: { $0.text == "Borderless" })
                    && state.floatingLabels.contains(where: { $0.id == "diagram_lbl" })
            }
        }
        XCTAssertTrue(synced)

        // Picture 1280x800 -> screen 1512x982 => ptScale = (1.18125 + 1.2275) * 0.5 = 1.204375
        let defaultPill = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Default Pill" }))
        XCTAssertEqual(defaultPill.backing, .dark)
        XCTAssertEqual(defaultPill.backgroundColor, "black")
        XCTAssertEqual(defaultPill.fontSize, 29.0, accuracy: 0.5)

        let bigBlue = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Big Blue" }))
        XCTAssertEqual(bigBlue.backing, .dark)
        XCTAssertEqual(bigBlue.backgroundColor, "blue")
        XCTAssertEqual(bigBlue.fontSize, 58.0, accuracy: 0.5)

        let borderless = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Borderless" }))
        XCTAssertEqual(borderless.backing, .off)
        XCTAssertNil(borderless.backgroundColor)

        let diagramLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "diagram_lbl" }))
        XCTAssertEqual(diagramLabel.backing, .off)
        XCTAssertNil(diagramLabel.backgroundColor)

        // 5. `clear` + resized `ink text1` cleanly replaces earlier text without stacking
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 96 400,200:Huge Reply", pictureBounds: bounds)
        )
        let replaced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.count == 1 && state.floatingLabels[0].text == "Huge Reply"
            }
        }
        XCTAssertTrue(replaced, "clear followed by ink text1 must replace prior labels without stacking")
        XCTAssertEqual(state.floatingLabels[0].fontSize, 116.0, accuracy: 0.5)
        XCTAssertEqual(state.floatingLabels[0].backing, .dark)
        XCTAssertEqual(state.floatingLabels[0].backgroundColor, "black")
    }

    @MainActor
    func testFitContentPillHugsShortTextWrapsLongTextAndScalesWithFontSize() {
        let canvasSize = CGSize(width: 1280, height: 800)

        let shortLabel = FloatingLabel(
            id: "short",
            text: "Done!",
            x: 0.3,
            y: 0.25,
            color: "white",
            fontSize: 20,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let longLabel = FloatingLabel(
            id: "long",
            text: "This is a much longer visual reply designed to exceed the available horizontal width so that the fit-content pill wraps cleanly onto multiple lines without overflowing the right edge of the desktop canvas.",
            x: 0.3,
            y: 0.25,
            color: "white",
            fontSize: 20,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let bigLabel = FloatingLabel(
            id: "big",
            text: "Done!",
            x: 0.3,
            y: 0.25,
            color: "white",
            fontSize: 56,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )

        let shortHost = NSHostingView(rootView: FloatingLabelBadgeView(label: shortLabel, canvasSize: canvasSize))
        let longHost = NSHostingView(rootView: FloatingLabelBadgeView(label: longLabel, canvasSize: canvasSize))
        let bigHost = NSHostingView(rootView: FloatingLabelBadgeView(label: bigLabel, canvasSize: canvasSize))

        let shortSize = shortHost.fittingSize
        let longSize = longHost.fittingSize
        let bigSize = bigHost.fittingSize

        // Short single-line text must hug its content tightly (never stretch across the remaining ~896pt width)
        XCTAssertGreaterThan(shortSize.width, 40)
        XCTAssertLessThan(shortSize.width, 160, "Short pill must fit content tightly instead of stretching to maxTextWidth")

        // Long text wraps cleanly within canvas bounds and grows vertically
        let remainingWidth = canvasSize.width - CGFloat(longLabel.x) * canvasSize.width
        XCTAssertLessThanOrEqual(longSize.width, remainingWidth)
        XCTAssertGreaterThan(longSize.height, shortSize.height * 1.4, "Long text must wrap onto multiple lines")

        // Enlarged font size visibly grows both width and height
        XCTAssertGreaterThan(bigSize.width, shortSize.width * 1.8)
        XCTAssertGreaterThan(bigSize.height, shortSize.height * 1.8)
    }

    func testSystemPromptDefaultsVisualRepliesToInkText1AndClearBeforeResize() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .reply,
                pictureWidth: 1280,
                pictureHeight: 800
            )
        )
        XCTAssertTrue(prompt.contains("default to `ink text1"), "Visual replies must default to ink text1")
        XCTAssertTrue(prompt.contains("fit-content pill"), "Prompt must explain automatic fit-content pill backing")
        XCTAssertFalse(
            prompt.localizedCaseInsensitiveContains("multi-item cards"),
            "Prompt must not push multi-item visual replies/lists onto explicit platter+label"
        )
        XCTAssertTrue(
            prompt.contains("BOTH single-line and multi-line visual answers, lists, and meeting summaries"),
            "Prompt must unify single-line and multi-line replies under one ink text1 command"
        )
        XCTAssertTrue(
            prompt.contains(#"Tomorrow's schedule:\n10:00 Design sync\n14:30 Project review"#),
            "Prompt must include a concise 3-line escaped \\n ink text1 example"
        )
        XCTAssertTrue(
            prompt.contains("reserve explicit `platter`+`label` only for diagram/canvas layouts"),
            "Prompt must reserve explicit platter+label strictly for diagram/canvas layouts"
        )
        XCTAssertTrue(prompt.contains("reuse stable `id` (or `clear id NAME`) when resizing/replacing text"), "Prompt must teach named id in-place update rather than bare clear when resizing/replacing replies")
        XCTAssertFalse(
            prompt.contains("platter 400,120,760,188 tint black radius 16 id reply_bg"),
            "Default visual reply example must not teach oversized manual black platter rectangles"
        )
    }

    @MainActor
    func testHoverCloseDismissalRemovesBackingInkTextAndLabelWithoutResurrection() async throws {
        let state = AppState()
        let frame = try makeFrame(
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1512,
            screenHeight: 982
        )
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // Create two `ink text1` replies and one vector `label`
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 300,200:First Reply", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 cyan 24 300,260:Keep Me", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,320 white style body id note_lbl : Sticky Note", pictureBounds: bounds)
        )
        let initialSynced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "First Reply" })
                    && state.floatingLabels.contains(where: { $0.text == "Keep Me" })
                    && state.floatingLabels.contains(where: { $0.id == "note_lbl" })
            }
        }
        XCTAssertTrue(initialSynced)

        // Simulate user clicking hover `×` on "First Reply" (`ink_text_*`) and "note_lbl" (`label`)
        let firstReplyID = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "First Reply" })?.id)
        XCTAssertTrue(firstReplyID.hasPrefix("ink_text_"))
        XCTAssertTrue(state.removeFloatingLabel(id: firstReplyID))
        state.onFloatingLabelDismissed?(firstReplyID)

        XCTAssertTrue(state.removeFloatingLabel(id: "note_lbl"))
        state.onFloatingLabelDismissed?("note_lbl")

        // Subsequent `ink` and vector drawing commands trigger `syncInkLayerToAppState()` & `syncDrawingOverlayToAppState()`.
        // Neither manually dismissed label may resurrect.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen red 4 100,100 200,150", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 300,380:Third Reply", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 50,50,150,120 green id check_box", pictureBounds: bounds)
        )
        let afterSync = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Third Reply" })
                    && state.drawnShapes.contains(where: { $0.shapeID == "check_box" })
                    && state.drawnShapes.contains(where: { ($0.shapeID ?? "").hasPrefix("ink_") })
            }
        }
        XCTAssertTrue(afterSync)
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.id == firstReplyID || $0.text == "First Reply" }),
            "Dismissed ink_text_* reply must not resurrect after subsequent ink commands"
        )
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.id == "note_lbl" }),
            "Dismissed vector label must not resurrect after subsequent drawing commands"
        )
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Keep Me" }))
    }

    func testInkCloseHitTesterEstimatedLabelBoundsSupportsTopLeftAndCenteredAnchors() {
        let display = CGRect(x: 0, y: 0, width: 1280, height: 800)

        // 1. Top-left anchored `ink text1` pill starts at `(clampedX, clampedY)` (NOT shifted left/up by half size)
        let topLeftLabel = FloatingLabel(
            id: "ink_text_12345678",
            text: "Highlighted target button.",
            x: 400.0 / 1280.0,
            y: 130.0 / 800.0,
            color: "white",
            fontSize: 24,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let tlBounds = InkCloseHitTester.estimatedLabelBounds(for: topLeftLabel, displayBounds: display)
        XCTAssertEqual(tlBounds.minX, 400.0, accuracy: 0.5, "anchorTopLeft label must start at clampedX")
        XCTAssertEqual(tlBounds.minY, 130.0, accuracy: 0.5, "anchorTopLeft label must start at clampedY")
        XCTAssertTrue(display.contains(tlBounds), "Bounds must remain inside displayBounds")
        let tlClose = InkCloseHitTester.closeButtonCenterCG(for: tlBounds, displayBounds: display)
        XCTAssertEqual(tlClose.x, tlBounds.maxX + 6.0, accuracy: 0.5, "Close button must sit at pill top-right")
        XCTAssertEqual(tlClose.y, tlBounds.minY - 6.0, accuracy: 0.5)

        // 2. Large `ink text1` pill (96pt) scales past the old 420pt cap and stays clamped inside displayBounds
        let hugeLabel = FloatingLabel(
            id: "ink_text_huge0001",
            text: "HUGE REPLY!",
            x: 200.0 / 1280.0,
            y: 160.0 / 800.0,
            color: "white",
            fontSize: 96,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let hugeBounds = InkCloseHitTester.estimatedLabelBounds(for: hugeLabel, displayBounds: display)
        XCTAssertEqual(hugeBounds.minX, 200.0, accuracy: 0.5)
        XCTAssertEqual(hugeBounds.minY, 160.0, accuracy: 0.5)
        XCTAssertGreaterThan(hugeBounds.width, 420.0, "Large 96pt pill width must not be artificially capped at 420pt")
        XCTAssertGreaterThan(hugeBounds.height, 120.0)
        XCTAssertTrue(display.contains(hugeBounds))
        let hugeClose = InkCloseHitTester.closeButtonCenterCG(for: hugeBounds, displayBounds: display)
        XCTAssertEqual(hugeClose.x, hugeBounds.maxX + 6.0, accuracy: 0.5)
        XCTAssertEqual(hugeClose.y, hugeBounds.minY - 6.0, accuracy: 0.5)

        // 3. Edge clamping on a secondary display with non-zero origin
        let secondaryDisplay = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let cornerLabel = FloatingLabel(
            id: "ink_text_edge0001",
            text: "Near bottom-right corner",
            x: 0.98,
            y: 0.96,
            color: "white",
            fontSize: 32,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let cornerBounds = InkCloseHitTester.estimatedLabelBounds(for: cornerLabel, displayBounds: secondaryDisplay)
        XCTAssertTrue(secondaryDisplay.contains(cornerBounds), "Corner-clamped bounds must fit within secondary display")

        // 4. Centered label (`anchorTopLeft == false`) stays centered around `(clampedX, clampedY)`
        let centeredLabel = FloatingLabel(
            id: "centered_tag",
            text: "Center Tag",
            x: 0.5,
            y: 0.5,
            color: "white",
            fontSize: 20,
            backing: .off,
            anchorTopLeft: false
        )
        let centeredBounds = InkCloseHitTester.estimatedLabelBounds(for: centeredLabel, displayBounds: display)
        XCTAssertEqual(centeredBounds.midX, 640.0, accuracy: 0.5, "Centered label must remain centered horizontally")
        XCTAssertEqual(centeredBounds.midY, 400.0, accuracy: 0.5, "Centered label must remain centered vertically")
        XCTAssertTrue(display.contains(centeredBounds))
    }

    // MARK: - 6. Picture-px -> Screen-pt Scaling, Backdrop Luminance Auto-Pill & Voice Modality

    private func makeSolidImage(
        width: Int = 160,
        height: Int = 100,
        r: CGFloat,
        g: CGFloat,
        b: CGFloat
    ) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "LiveAuditFixesTests", code: 2)
        }
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else {
            throw NSError(domain: "LiveAuditFixesTests", code: 3)
        }
        return img
    }

    private func makeSplitTopLightBottomDarkImage(width: Int = 200, height: Int = 100) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "LiveAuditFixesTests", code: 4)
        }
        // CGContext has bottom-left origin: y=[0, height/2) is bottom half (dark), y=[height/2, height) is top half (light).
        ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        guard let img = ctx.makeImage() else {
            throw NSError(domain: "LiveAuditFixesTests", code: 5)
        }
        return img
    }

    private func makeFrame(
        cgImage: CGImage,
        imageWidth: Int = 1280,
        imageHeight: Int = 831,
        screenWidth: Double = 1512,
        screenHeight: Double = 982
    ) -> CapturedFrame {
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: Data([0xFF, 0xD8, 0x42, 0xFF, 0xD9]),
            geometry: geometry,
            thumbnail: [UInt8](repeating: 0x42, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    func testInkText1AndExplicitLabelSizeScalePicturePixelsToScreenPointsWhilePreservingNamedStyles() async throws {
        // 1. Tier-1 stays immutable across display densities while Tier-2 emits exact `default_text1_px` (20pt / ppp).
        let mbpPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                displayPointsPerPixel: 1512.0 / 1280.0,
                pictureWidth: 1280,
                pictureHeight: 831
            )
        )
        let external4KPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                displayPointsPerPixel: 2.0,
                pictureWidth: 1280,
                pictureHeight: 720
            )
        )
        XCTAssertEqual(mbpPrompt, external4KPrompt, "Tier-1 prompt must stay byte-identical across display densities")

        let mbpHeader = SkydiveSystemPrompt.buildTurnHeader(
            SkydiveSystemPrompt.TurnState(
                dateString: "2026-12-30",
                timeString: "10:00:00",
                monotonicSeconds: 1.0,
                frameTimestampSeconds: 1.0,
                pictureWidth: 1280,
                pictureHeight: 831,
                displayPointsPerPixel: 1512.0 / 1280.0
            )
        )
        XCTAssertTrue(mbpHeader.contains("default_text1_px: 17"), "20pt at 1.18125 pt/px should yield 17px in Tier-2")

        let external4KHeader = SkydiveSystemPrompt.buildTurnHeader(
            SkydiveSystemPrompt.TurnState(
                dateString: "2026-12-30",
                timeString: "10:00:00",
                monotonicSeconds: 1.0,
                frameTimestampSeconds: 1.0,
                pictureWidth: 1280,
                pictureHeight: 720,
                displayPointsPerPixel: 2.0
            )
        )
        XCTAssertTrue(external4KHeader.contains("default_text1_px: 10"), "20pt at 2.0 pt/px should yield 10px in Tier-2")

        // 2. DesktopSession scales `ink text1` and explicit numeric `label size N` from picture px -> screen pt,
        //    while keeping named Apple typography `style` presets in native screen points.
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        // 1280x720 picture -> 2560x1440 screen => ptScale = 2.0
        session.commandExecutor.updateCoordinateSpace(
            DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 10 300,200:Scaled Ink", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,280 white size 12 id num_lbl : Numeric Size", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,360 white style title2 id styled_lbl : Native Style", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Scaled Ink" })
                    && state.floatingLabels.contains(where: { $0.id == "num_lbl" })
                    && state.floatingLabels.contains(where: { $0.id == "styled_lbl" })
            }
        }
        XCTAssertTrue(synced)

        let inkLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Scaled Ink" }))
        XCTAssertEqual(inkLabel.fontSize, 20.0, accuracy: 0.5, "10px picture size * 2.0 pt/px = 20pt")

        let numericLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "num_lbl" }))
        XCTAssertEqual(numericLabel.fontSize, 24.0, accuracy: 0.5, "12px explicit label size * 2.0 pt/px = 24pt")

        let styledLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "styled_lbl" }))
        let expectedTitle2Pts = try XCTUnwrap(DrawingLabelLayer.spec(for: "title2")?.points)
        XCTAssertEqual(styledLabel.fontSize, expectedTitle2Pts, accuracy: 0.5, "Named Apple style preset must remain in native screen points (unscaled by ptScale=2.0)")
    }

    @MainActor
    func testBareLabelWithoutStyleOrSizeRemainsNative17PtWhileExplicitSizeScalesByPtScale() async throws {
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        // 1280x720 picture -> 2560x1440 screen => ptScale = 2.0
        session.commandExecutor.updateCoordinateSpace(
            DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        // 1. Bare `label` with neither `style` nor `size` must NOT be multiplied by ptScale (stays native 17pt, not 34pt).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,200 white id bare_lbl : Hello", pictureBounds: bounds)
        )
        // 2. Explicit numeric `size 14` scales from picture px to screen pt: 14 * 2.0 = 28pt.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,280 white size 14 id scaled_lbl : Scaled", pictureBounds: bounds)
        )
        // 3. Named Apple style presets remain in native screen points (title1=22pt, title2=17pt).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,360 white style title1 id title1_lbl : Title1", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 300,440 white style title2 id title2_lbl : Title2", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.id == "bare_lbl" })
                    && state.floatingLabels.contains(where: { $0.id == "scaled_lbl" })
                    && state.floatingLabels.contains(where: { $0.id == "title1_lbl" })
                    && state.floatingLabels.contains(where: { $0.id == "title2_lbl" })
            }
        }
        XCTAssertTrue(synced)

        let drawings = session.drawingOverlay.allDrawings(for: .desktop)
        XCTAssertEqual(drawings.first(where: { $0.id == "bare_lbl" })?.textStyle?.hasExplicitPixelSize, false)
        XCTAssertEqual(drawings.first(where: { $0.id == "scaled_lbl" })?.textStyle?.hasExplicitPixelSize, true)
        XCTAssertEqual(drawings.first(where: { $0.id == "title1_lbl" })?.textStyle?.hasExplicitPixelSize, false)
        XCTAssertEqual(drawings.first(where: { $0.id == "title2_lbl" })?.textStyle?.hasExplicitPixelSize, false)

        let bareLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "bare_lbl" }))
        XCTAssertEqual(bareLabel.fontSize, 17.0, accuracy: 0.5, "Bare default label must stay native 17pt on ptScale=2.0 display (not 34pt)")

        let scaledLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "scaled_lbl" }))
        XCTAssertEqual(scaledLabel.fontSize, 28.0, accuracy: 0.5, "Explicit numeric size 14px * 2.0 pt/px = 28pt")

        let title1Label = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "title1_lbl" }))
        let expectedTitle1Pts = try XCTUnwrap(DrawingLabelLayer.spec(for: "title1")?.points)
        XCTAssertEqual(title1Label.fontSize, expectedTitle1Pts, accuracy: 0.5)

        let title2Label = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "title2_lbl" }))
        let expectedTitle2Pts = try XCTUnwrap(DrawingLabelLayer.spec(for: "title2")?.points)
        XCTAssertEqual(title2Label.fontSize, expectedTitle2Pts, accuracy: 0.5)
    }

    func testBackdropContrastResolverSamplesLuminanceWithTopLeftOriginAndEdgeClamping() throws {
        let darkImg = try makeSolidImage(r: 0.0, g: 0.0, b: 0.0)
        let lightImg = try makeSolidImage(r: 1.0, g: 1.0, b: 1.0)
        let splitImg = try makeSplitTopLightBottomDarkImage()

        let darkLuma = try XCTUnwrap(BackdropContrastResolver.sampleRelativeLuminance(in: darkImg, normalizedAnchor: CGPoint(x: 0.3, y: 0.3)))
        let lightLuma = try XCTUnwrap(BackdropContrastResolver.sampleRelativeLuminance(in: lightImg, normalizedAnchor: CGPoint(x: 0.3, y: 0.3)))
        XCTAssertEqual(darkLuma, 0.0, accuracy: 0.01)
        XCTAssertEqual(lightLuma, 1.0, accuracy: 0.01)

        // Top-left origin check: top half (y=0.1) is white (~1.0), bottom half (y=0.7) is black (~0.0)
        let topLuma = try XCTUnwrap(BackdropContrastResolver.sampleRelativeLuminance(in: splitImg, normalizedAnchor: CGPoint(x: 0.2, y: 0.1)))
        let bottomLuma = try XCTUnwrap(BackdropContrastResolver.sampleRelativeLuminance(in: splitImg, normalizedAnchor: CGPoint(x: 0.2, y: 0.7)))
        XCTAssertGreaterThan(topLuma, 0.95)
        XCTAssertLessThan(bottomLuma, 0.05)

        // Edge-clamped anchor near bottom-right corner must remain valid without crashing or returning nil
        let edgeLuma = try XCTUnwrap(BackdropContrastResolver.sampleRelativeLuminance(in: splitImg, normalizedAnchor: CGPoint(x: 0.995, y: 0.995)))
        XCTAssertLessThan(edgeLuma, 0.05)

        // Monochrome vs chromatic detection
        XCTAssertTrue(BackdropContrastResolver.isMonochromeOrDefaultColor(nil))
        XCTAssertTrue(BackdropContrastResolver.isMonochromeOrDefaultColor("white"))
        XCTAssertTrue(BackdropContrastResolver.isMonochromeOrDefaultColor("BLACK"))
        XCTAssertTrue(BackdropContrastResolver.isMonochromeOrDefaultColor("白色"))
        XCTAssertTrue(BackdropContrastResolver.isMonochromeOrDefaultColor("黑"))
        XCTAssertFalse(BackdropContrastResolver.isMonochromeOrDefaultColor("cyan"))
        XCTAssertFalse(BackdropContrastResolver.isMonochromeOrDefaultColor("red"))
        XCTAssertFalse(BackdropContrastResolver.isMonochromeOrDefaultColor("yellow"))
    }

    @MainActor
    func testDesktopSessionAutoContrastInkText1OverDarkAndLightBackdropsPreservesAccentsAndExplicitBg() async throws {
        // Tier-1 prompt guides backdrop contrast matching
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .reply)
        )
        XCTAssertTrue(prompt.contains("ink text1 black"))
        XCTAssertTrue(prompt.contains("ink text1 white"))

        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        let splitFrame = makeFrame(
            cgImage: try makeSplitTopLightBottomDarkImage(width: 200, height: 100),
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1280,
            screenHeight: 800
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: splitFrame.geometry))
        session.setLatestFrameForTesting(splitFrame)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // 1. Dark bottom half (y=600 -> normY=0.75, luma < 0.35): default monochrome white flips to white pill + black text
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 200,600:Over Dark", pictureBounds: bounds)
        )
        // 2. Light top half (y=100 -> normY=0.125, luma >= 0.35): monochrome black flips to black pill + white text
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 black 20 200,100:Over Light", pictureBounds: bounds)
        )
        // 3. Chromatic accent color (`cyan`) over dark half is preserved untouched
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 cyan 20 500,600:Accent Cyan", pictureBounds: bounds)
        )
        // 4. Explicit `ink bg on blue` overrides backdrop luminance fallback (even after subsequent `ink bg off`)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg on blue", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 800,600:Explicit Blue", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg off", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 800,100:Borderless White", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Over Dark" })
                    && state.floatingLabels.contains(where: { $0.text == "Over Light" })
                    && state.floatingLabels.contains(where: { $0.text == "Accent Cyan" })
                    && state.floatingLabels.contains(where: { $0.text == "Explicit Blue" })
                    && state.floatingLabels.contains(where: { $0.text == "Borderless White" })
            }
        }
        XCTAssertTrue(synced)

        let overDark = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Over Dark" }))
        XCTAssertEqual(overDark.color, "black")
        XCTAssertEqual(overDark.backgroundColor, "white")
        XCTAssertEqual(overDark.backing, .dark)

        let overLight = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Over Light" }))
        XCTAssertEqual(overLight.color, "white")
        XCTAssertEqual(overLight.backgroundColor, "black")
        XCTAssertEqual(overLight.backing, .dark)

        let accentCyan = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Accent Cyan" }))
        XCTAssertEqual(accentCyan.color, "cyan")
        XCTAssertEqual(accentCyan.backgroundColor, "black")

        let explicitBlue = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Explicit Blue" }))
        XCTAssertEqual(explicitBlue.color, "white")
        XCTAssertEqual(explicitBlue.backgroundColor, "blue")
        XCTAssertEqual(explicitBlue.backing, .dark)

        let borderless = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Borderless White" }))
        XCTAssertEqual(borderless.backing, .off)
        XCTAssertNil(borderless.backgroundColor)
    }

    @MainActor
    func testBareInkBgOnKeepsAutoContrastEnabledWhileExplicitBgColorLocksTint() async throws {
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        let darkFrame = makeFrame(
            cgImage: try makeSolidImage(r: 0.0, g: 0.0, b: 0.0),
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1280,
            screenHeight: 800
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: darkFrame.geometry))
        session.setLatestFrameForTesting(darkFrame)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // Turn pill backing off, then re-enable with bare `ink bg on` (no color argument).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg off", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg on", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 14 200,120:Auto", pictureBounds: bounds)
        )

        // Now explicitly specify a background color with `ink bg on red`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink bg on red", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 14 200,200:Red Pill", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Auto" })
                    && state.floatingLabels.contains(where: { $0.text == "Red Pill" })
            }
        }
        XCTAssertTrue(synced)

        let autoEntry = try XCTUnwrap(session.inkLayer.texts.first(where: { $0.text == "Auto" }))
        XCTAssertFalse(autoEntry.explicitBackground, "Bare `ink bg on` must not set explicitBackground=true")
        let autoLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Auto" }))
        XCTAssertEqual(autoLabel.color, "black", "Auto-contrast over dark backdrop must resolve to black text on white pill")
        XCTAssertEqual(autoLabel.backgroundColor, "white")
        XCTAssertEqual(autoLabel.backing, .dark)

        let redEntry = try XCTUnwrap(session.inkLayer.texts.first(where: { $0.text == "Red Pill" }))
        XCTAssertTrue(redEntry.explicitBackground, "`ink bg on red` must set explicitBackground=true")
        let redLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Red Pill" }))
        XCTAssertEqual(redLabel.color, "white")
        XCTAssertEqual(redLabel.backgroundColor, "red")
        XCTAssertEqual(redLabel.backing, .dark)
    }

    @MainActor
    func testHistoricalInkText1PillContrastIsCachedAcrossLaterBackdropFrameChanges() async throws {
        let state = AppState()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        let darkFrame = makeFrame(
            cgImage: try makeSolidImage(r: 0.0, g: 0.0, b: 0.0),
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1280,
            screenHeight: 800
        )
        let lightFrame = makeFrame(
            cgImage: try makeSolidImage(r: 1.0, g: 1.0, b: 1.0),
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1280,
            screenHeight: 800
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: darkFrame.geometry))
        session.setLatestFrameForTesting(darkFrame)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // 1. Create first `ink text1` over a dark (#000000) frame -> resolves to white pill with black text.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 200,120:First Pill", pictureBounds: bounds)
        )
        let firstSynced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "First Pill" })
            }
        }
        XCTAssertTrue(firstSynced)
        let initialFirst = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "First Pill" }))
        XCTAssertEqual(initialFirst.backgroundColor, "white")
        XCTAssertEqual(initialFirst.color, "black")

        // 2. Switch backdrop to a pure white (#FFFFFF) frame and add a second `ink text1` (triggers resync).
        session.setLatestFrameForTesting(lightFrame)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 black 16 200,220:Second Pill", pictureBounds: bounds)
        )
        let secondSynced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Second Pill" })
            }
        }
        XCTAssertTrue(secondSynced)

        // First pill must retain its cached white pill contrast (never flip on subsequent frames).
        let persistedFirst = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "First Pill" }))
        XCTAssertEqual(persistedFirst.backgroundColor, "white", "Historical ink text1 pill must not flip when later frames change brightness")
        XCTAssertEqual(persistedFirst.color, "black")

        // Second pill resolves against the new light backdrop to black pill with white text.
        let secondPill = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Second Pill" }))
        XCTAssertEqual(secondPill.backgroundColor, "black")
        XCTAssertEqual(secondPill.color, "white")
    }

    @MainActor
    func testVoiceAndTextInputModalityAwarenessInSessionPromptAndTurnHeaders() async throws {
        // 1. Session prompt explains voice modality + visual-only replies
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .reply)
        )
        XCTAssertTrue(prompt.contains("Input: voice"))
        XCTAssertTrue(prompt.contains("microphone"))
        XCTAssertTrue(prompt.contains("no TTS"))

        // 2. TurnState & buildTurnHeader emit exact Input lines
        var voiceState = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-23",
            timeString: "17:00:00",
            monotonicSeconds: 10.0,
            frameTimestampSeconds: 9.9
        )
        XCTAssertNil(voiceState.inputSource)
        XCTAssertFalse(SkydiveSystemPrompt.buildTurnHeader(voiceState).contains("Input:"))

        voiceState.inputSource = "voice"
        XCTAssertTrue(
            SkydiveSystemPrompt.buildTurnHeader(voiceState).contains("Input: voice (live microphone transcript)")
        )

        var textState = voiceState
        textState.inputSource = "text"
        let textHeader = SkydiveSystemPrompt.buildTurnHeader(textState)
        XCTAssertTrue(textHeader.contains("Input: text"))
        XCTAssertFalse(textHeader.contains("live microphone transcript"))

        // 3. DesktopSession threads `source` end-to-end for both text and voice turns (+ continuation)
        let frame = try makeFrame()
        let transport = StubTransport()
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.postActionSleep = { _ in }
        env.pressKeysAction = { _, _ in true }

        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        // Text turn
        session.submitTextPrompt("帮我看一下屏幕")
        let textSent = await waitUntil { await transport.sentBatches.count == 1 }
        XCTAssertTrue(textSent)
        let firstBatch = await transport.sentBatches[0].text
        XCTAssertTrue(firstBatch.contains("Input: text"), "Text prompt must emit 'Input: text' header")

        // Complete text turn cleanly before starting a fresh voice turn.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let textTurnDone = await waitUntil { await MainActor.run { session.state.phase == .idle } }
        XCTAssertTrue(textTurnDone)

        // Voice turn via final microphone transcript + continuation turn
        session.dispatchEventForTesting(.userTranscript("你能听到我说话吗", isFinal: true))
        let voiceSent = await waitUntil { await transport.sentBatches.count == 2 }
        XCTAssertTrue(voiceSent)
        let secondBatch = await transport.sentBatches[1].text
        XCTAssertTrue(
            secondBatch.contains("Input: voice (live microphone transcript)"),
            "Voice transcript turn must emit 'Input: voice (live microphone transcript)' header"
        )

        // Trigger a continuation within the voice turn and verify modality persists
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        session.dispatchEventForTesting(.responseDone)
        let contSent = await waitUntil { await transport.sentBatches.count == 3 }
        XCTAssertTrue(contSent)
        let thirdBatch = await transport.sentBatches[2].text
        XCTAssertTrue(
            thirdBatch.contains("Input: voice (live microphone transcript)"),
            "Continuation within a voice turn must preserve 'Input: voice (live microphone transcript)'"
        )
    }
}
