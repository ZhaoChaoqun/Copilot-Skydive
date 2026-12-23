import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

/// Regression tests for Issue #16:
/// 1. New user turns (`submitPrompt`, text & voice) auto-clear stale desktop `ink text1` pills while preserving canvas-scoped `ink text1` and ink strokes.
/// 2. `stopVoiceSession()` clears lingering desktop `ink text1` pills while preserving canvas-scoped `ink text1`.
/// 3. Overlapping `ink text1` entries replace prior pills in `InkLayer.handleText1` instead of stacking garbled text, while non-overlapping multi-callouts are preserved.
/// 4. Desktop `ink text1` pills scope visibility to the frontmost external app PID (`attachedAppPID`), hiding on app switch while canvas-scoped pills and headless tests remain intact.
/// 5. Plain left-click dismisses hit desktop `ink text1` pills (accounting for scaled picture-to-screen coordinates) without dismissing canvas-scoped or missed pills.
final class Issue16InkTextAutoClearTests: XCTestCase {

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
    }

    private actor StubTransport: RealtimeTransport {
        private var handler: (@Sendable (RealtimeEvent) -> Void)?
        private var isConnected = true

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
            self.handler = handler
        }

        func connect() async throws {
            isConnected = true
            handler?(.connected(backend: "stub"))
        }

        func disconnect() async {
            isConnected = false
        }

        func connected() async -> Bool { isConnected }

        func appendAudioPCM16(_ data: Data) async {}

        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}

        func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {}

        func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}

        func createResponse() async throws {}

        func cancelResponse() async {}
    }

    private func makeFrame(
        imageWidth: Int = 1280,
        imageHeight: Int = 800,
        screenWidth: Double = 1512,
        screenHeight: Double = 982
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
            throw NSError(domain: "Issue16InkTextAutoClearTests", code: 1)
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
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0x42, 0xFF, 0xD9]),
            geometry: geometry,
            thumbnail: [UInt8](repeating: 0x42, count: 640),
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

    // MARK: - 1. New-Turn Auto-Clear in `submitPrompt`

    @MainActor
    func testSubmitPromptAutoClearsPriorTurnDesktopInkTextWhilePreservingCanvasInkTextAndStrokes() async throws {
        let state = AppState()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.audioStart = {}
        env.postActionSleep = { _ in }
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // Open a floating canvas, add a pen stroke, a canvas-scoped `ink text1`, and a desktop `ink text1`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id board title "Board" 40,40,360,260"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen red 4 500,120 620,180", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 100,100:Canvas Note", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 600,300:Prior Turn Reply", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Canvas Note" && $0.canvasID == "board" })
                    && state.floatingLabels.contains(where: { $0.text == "Prior Turn Reply" && $0.canvasID == nil })
                    && state.drawnShapes.contains(where: { ($0.shapeID ?? "").hasPrefix("ink_") })
            }
        }
        XCTAssertTrue(synced)
        XCTAssertEqual(session.inkLayer.texts.count, 2)

        // Starting a new text turn immediately clears stale desktop `ink text1` while preserving canvas text & strokes.
        session.submitTextPrompt("Next turn question")

        XCTAssertEqual(session.inkLayer.texts.map(\.text), ["Canvas Note"])
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.text == "Prior Turn Reply" }),
            "New text turn must clear prior-turn desktop ink text1 from AppState.floatingLabels"
        )
        XCTAssertTrue(
            state.floatingLabels.contains(where: { $0.text == "Canvas Note" && $0.canvasID == "board" }),
            "Canvas-scoped ink text1 must survive new user turns"
        )
        XCTAssertEqual(session.inkLayer.strokes.count, 1, "Non-text ink strokes must remain intact")
        XCTAssertTrue(state.drawnShapes.contains(where: { ($0.shapeID ?? "").hasPrefix("ink_") }))

        // Verify voice turn submission (`userTranscript(..., isFinal: true)`) also auto-clears desktop `ink text1`.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 18 640,360:Second Turn Reply", pictureBounds: bounds)
        )
        let secondSynced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Second Turn Reply" })
            }
        }
        XCTAssertTrue(secondSynced)

        session.dispatchEventForTesting(.userTranscript("Voice follow up", isFinal: true))

        XCTAssertEqual(session.inkLayer.texts.map(\.text), ["Canvas Note"])
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.text == "Second Turn Reply" }),
            "New voice turn must clear prior-turn desktop ink text1"
        )
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Canvas Note" && $0.canvasID == "board" }))

        session.interrupt()
    }

    // MARK: - 2. Voice Session Stop Cleanup

    @MainActor
    func testStopVoiceSessionClearsStaleDesktopInkTextsWhilePreservingCanvasInkTexts() async throws {
        let state = AppState()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.audioStart = {}
        env.postActionSleep = { _ in }
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id scratch title "Scratch" 40,40,360,260"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 100,100:Keep In Canvas", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 520,300:Lingering Voice Reply", pictureBounds: bounds)
        )
        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Keep In Canvas" })
                    && state.floatingLabels.contains(where: { $0.text == "Lingering Voice Reply" })
            }
        }
        XCTAssertTrue(synced)

        session.stopVoiceSession()

        XCTAssertEqual(session.inkLayer.texts.map(\.text), ["Keep In Canvas"])
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.text == "Lingering Voice Reply" }),
            "stopVoiceSession must clear lingering desktop ink text1 pills"
        )
        XCTAssertTrue(
            state.floatingLabels.contains(where: { $0.text == "Keep In Canvas" && $0.canvasID == "scratch" }),
            "stopVoiceSession must preserve canvas-scoped ink text1 pills"
        )
    }

    // MARK: - 3. Overlap Replacement vs Non-Overlapping Multi-Callouts

    func testHandleText1ReplacesOverlappingPillsAndPreservesNonOverlappingMultiCallouts() throws {
        let ink = InkLayer(pictureSize: CGSize(width: 1280, height: 800))

        // Horizontal overlap on the same row (matching Issue #16 live-test regression).
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 13,
            points: [SkydiveAppEvent.Point(x: 315, y: 530)],
            text: "用方向键移动方块；相同数字相撞会合并，目标是合成 2048。"
        ))
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 13,
            points: [SkydiveAppEvent.Point(x: 450, y: 530)],
            text: "好的，请说上、下、左或右。"
        ))
        XCTAssertEqual(
            ink.texts.map(\.text),
            ["好的，请说上、下、左或右。"],
            "Overlapping horizontal ink text1 pill must replace prior pill instead of stacking garbled text"
        )

        // Same-anchor replacement.
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 16,
            points: [SkydiveAppEvent.Point(x: 450, y: 530)],
            text: "Updated Reply"
        ))
        XCTAssertEqual(ink.texts.map(\.text), ["Updated Reply"])

        // Distinct non-overlapping multi-callout coordinates in the same turn are preserved.
        ink.reset()
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "white",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 300, y: 200)],
            text: "Callout One"
        ))
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "cyan",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 300, y: 260)],
            text: "Callout Two"
        ))
        _ = try ink.execute(InkCommand(
            tool: .text1,
            gesture: .text,
            color: "yellow",
            size: 24,
            points: [SkydiveAppEvent.Point(x: 700, y: 200)],
            text: "Callout Three"
        ))
        XCTAssertEqual(
            ink.texts.map(\.text),
            ["Callout One", "Callout Two", "Callout Three"],
            "Non-overlapping multi-callout ink text1 entries must all be preserved"
        )
    }

    // MARK: - 4. Frontmost-App Scoping (`attachedAppPID`) & App-Switch Visibility

    @MainActor
    func testDesktopInkText1IsScopedToFrontmostAppPIDAndHidesOnAppSwitchWhileCanvasRemainsVisible() async throws {
        let state = AppState()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [:])
        let currentApp = LockedBox(AppIdentity(name: "ChatApp", bundleID: "com.example.chat", pid: 4101))
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.frontmostAppProvider = { currentApp.value }
        env.audioStart = {}
        env.postActionSleep = { _ in }

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        state.activeExternalAppPID = 4101
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id notes title "Notes" 40,40,340,240"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 100,100:Canvas Sticky", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 480,150:ChatApp Reply", pictureBounds: bounds)
        )

        let syncedAppA = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "ChatApp Reply" })
                    && state.floatingLabels.contains(where: { $0.text == "Canvas Sticky" })
            }
        }
        XCTAssertTrue(syncedAppA)

        let appALabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "ChatApp Reply" }))
        let canvasLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Canvas Sticky" }))
        XCTAssertEqual(appALabel.attachedAppPID, 4101)
        XCTAssertNil(canvasLabel.attachedAppPID, "Canvas-scoped ink text1 must not be bound to an external app PID")
        XCTAssertEqual(state.visibleDesktopLabels.map(\.text), ["ChatApp Reply"])

        // Switch frontmost app from ChatApp (4101) to BrowserApp (4202).
        currentApp.value = AppIdentity(name: "BrowserApp", bundleID: "com.example.browser", pid: 4202)
        state.activeExternalAppPID = 4202

        XCTAssertTrue(
            state.visibleDesktopLabels.isEmpty,
            "Switching to another external app must hide prior app's desktop ink text1 pills"
        )
        XCTAssertEqual(
            state.labels(forCanvas: "notes").map(\.text),
            ["Canvas Sticky"],
            "Canvas-scoped ink text1 must remain visible across app switches"
        )

        // Emit a new desktop ink text1 while BrowserApp (4202) is active; prior pill must keep its original PID (4101).
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 480,320:BrowserApp Reply", pictureBounds: bounds)
        )
        let syncedAppB = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "BrowserApp Reply" })
            }
        }
        XCTAssertTrue(syncedAppB)

        XCTAssertEqual(state.visibleDesktopLabels.map(\.text), ["BrowserApp Reply"])
        XCTAssertEqual(
            state.floatingLabels.first(where: { $0.text == "ChatApp Reply" })?.attachedAppPID,
            4101,
            "Subsequent ink sync on another app must not re-tag prior app's pill"
        )
        XCTAssertEqual(
            state.floatingLabels.first(where: { $0.text == "BrowserApp Reply" })?.attachedAppPID,
            4202
        )

        // Headless compatibility: when activeExternalAppPID is nil, desktop labels remain visible.
        state.activeExternalAppPID = nil
        XCTAssertEqual(
            Set(state.visibleDesktopLabels.map(\.text)),
            Set(["ChatApp Reply", "BrowserApp Reply"])
        )
    }

    // MARK: - 5. Plain Left-Click Dismissal

    @MainActor
    func testPlainLeftClickDismissesHitDesktopInkText1WithoutTouchingCanvasOrMissedPills() async throws {
        let state = AppState()
        // Use non-1:1 picture->screen scaling (1280x800 -> 1512x982) to verify coordinate round-tripping.
        let frame = try makeFrame(
            imageWidth: 1280,
            imageHeight: 800,
            screenWidth: 1512,
            screenHeight: 982
        )
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.audioStart = {}
        env.postActionSleep = { _ in }

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id board title "Board" 40,40,300,200"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 80,80:Canvas Pill", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 500,300:Target Pill", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 500,450:Other Pill", pictureBounds: bounds)
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Canvas Pill" })
                    && state.floatingLabels.contains(where: { $0.text == "Target Pill" })
                    && state.floatingLabels.contains(where: { $0.text == "Other Pill" })
            }
        }
        XCTAssertTrue(synced)

        // Plain left-click hitting "Target Pill" dismisses only "Target Pill".
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("move 520,310", pictureBounds: bounds)
        )
        let hitResult = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        )
        XCTAssertTrue(hitResult.dismissedAnnotation)
        XCTAssertEqual(hitResult.summary, "Dismissed annotation.")

        let targetRemoved = await waitUntil {
            await MainActor.run {
                !state.floatingLabels.contains(where: { $0.text == "Target Pill" })
            }
        }
        XCTAssertTrue(targetRemoved)
        XCTAssertEqual(Set(session.inkLayer.texts.map(\.text)), Set(["Canvas Pill", "Other Pill"]))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Other Pill" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Canvas Pill" }))

        // Plain left-click on canvas-scoped pill does not dismiss it as a desktop annotation.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("move 100,90", pictureBounds: bounds)
        )
        let canvasResult = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        )
        XCTAssertFalse(canvasResult.dismissedAnnotation)
        XCTAssertTrue(session.inkLayer.texts.contains(where: { $0.text == "Canvas Pill" }))

        // Plain left-click on empty desktop area does not dismiss "Other Pill".
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("move 900,700", pictureBounds: bounds)
        )
        let missResult = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        )
        XCTAssertFalse(missResult.dismissedAnnotation)
        XCTAssertTrue(session.inkLayer.texts.contains(where: { $0.text == "Other Pill" }))
    }

    // MARK: - 6. Multi-Display Cross-Display Cleanup & Canvas Overlap Isolation

    @MainActor
    func testMultiDisplayClearDesktopInkTextsPreventsDisplay1ResurrectionAfterSwitchingToDisplay2() async throws {
        let state = AppState()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.audioStart = {}
        env.postActionSleep = { _ in }

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202

        // Display 1: draw a pen stroke, a desktop ink text1, and a canvas-scoped ink text1.
        session.inkLayer.setActiveDisplay(display1)
        session.drawingOverlay.setActiveDisplay(display1)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id board title "Board" 40,40,340,240"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 4 500,120 620,180", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 100,100:Canvas Persisted", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 600,300:Display 1 Stale Reply", pictureBounds: bounds)
        )
        let display1Synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Display 1 Stale Reply" })
            }
        }
        XCTAssertTrue(display1Synced)

        // Switch active display to Display 2 and draw another desktop ink text1.
        session.inkLayer.setActiveDisplay(display2)
        session.drawingOverlay.setActiveDisplay(display2)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 520,260:Display 2 Stale Reply", pictureBounds: bounds)
        )
        let display2Synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Display 2 Stale Reply" })
            }
        }
        XCTAssertTrue(display2Synced)

        // Submitting a new prompt on Display 2 must clear desktop ink texts on BOTH Display 1 and Display 2.
        session.submitTextPrompt("Follow up on display 2")
        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).map(\.text), ["Canvas Persisted"])
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display2).isEmpty)
        XCTAssertEqual(session.inkLayer.strokes(forDisplay: display1).count, 1, "Display 1 strokes must be preserved")
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.text == "Display 1 Stale Reply" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.text == "Display 2 Stale Reply" }))
        session.interrupt()

        // Returning to Display 1 must NOT resurrect the cleared Display 1 desktop pill.
        session.inkLayer.setActiveDisplay(display1)
        session.drawingOverlay.setActiveDisplay(display1)
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.text == "Display 1 Stale Reply" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "Canvas Persisted" && $0.canvasID == "board" }))

        // Repeat with stopVoiceSession() while active display is Display 2.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 620,340:Display 1 Voice Reply", pictureBounds: bounds)
        )
        session.inkLayer.setActiveDisplay(display2)
        session.drawingOverlay.setActiveDisplay(display2)
        session.stopVoiceSession()

        XCTAssertEqual(session.inkLayer.texts(forDisplay: display1).map(\.text), ["Canvas Persisted"])
        session.inkLayer.setActiveDisplay(display1)
        session.drawingOverlay.setActiveDisplay(display1)
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(
            state.floatingLabels.contains(where: { $0.text == "Display 1 Voice Reply" }),
            "stopVoiceSession on Display 2 must clear Display 1 desktop ink text1 without resurrection"
        )
    }

    @MainActor
    func testWideDesktopInkText1NearFloatingCanvasDoesNotRemoveCanvasScopedInkText1() async throws {
        let state = AppState()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [:])
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in frame }
        env.audioStart = {}
        env.postActionSleep = { _ in }

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: StubTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: frame.geometry))
        session.inkLayer.pictureSize = CGSize(width: 1280, height: 800)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)

        // Open floating canvas at x=[300, 620], y=[200, 420] and add a canvas-scoped ink text1 inside it.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(#"canvas open id board title "Board" 300,200,620,420"#, pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 16 320,240:Canvas Note", pictureBounds: bounds)
        )

        // Place a wide desktop pill anchored just left of the canvas so its estimated bounds extend past x=320.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "ink text1 white 16 180,240:This is a wide desktop reply extending across the canvas boundary",
                pictureBounds: bounds
            )
        )

        let synced = await waitUntil {
            await MainActor.run {
                state.floatingLabels.contains(where: { $0.text == "Canvas Note" && $0.canvasID == "board" })
                    && state.floatingLabels.contains(where: {
                        $0.text == "This is a wide desktop reply extending across the canvas boundary" && $0.canvasID == nil
                    })
            }
        }
        XCTAssertTrue(synced, "Wide desktop ink text1 near a floating canvas must not remove canvas-scoped ink text1 entries")
        XCTAssertEqual(session.inkLayer.texts.count, 2)
    }
}
