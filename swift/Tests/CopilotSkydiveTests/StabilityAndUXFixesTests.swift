import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor OutboundRecorder {
    var payloads: [String] = []

    func append(_ payload: String) {
        payloads.append(payload)
    }

    func decodedEvents() -> [[String: Any]] {
        payloads.compactMap { raw in
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }
}

private actor VoiceTestMockTransport: RealtimeTransport {
    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var cancelCount = 0
    var createCount = 0
    var actions: [String] = []
    var activeResponseOpen = false
    var overlappedCreateDetected = false
    var emitResponseDoneOnCancel = false

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        actions.append("attach")
    }
    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}

    func createResponse() async throws {
        if activeResponseOpen {
            overlappedCreateDetected = true
        }
        activeResponseOpen = true
        createCount += 1
        actions.append("create")
    }

    func cancelResponse() async {
        cancelCount += 1
        actions.append("cancel")
        if emitResponseDoneOnCancel, activeResponseOpen {
            activeResponseOpen = false
            eventHandler?(.responseDone)
        }
    }

    func markResponseClosed() {
        activeResponseOpen = false
    }

    func setEmitResponseDoneOnCancel(_ value: Bool) {
        emitResponseDoneOnCancel = value
    }
}

final class StabilityAndUXFixesTests: XCTestCase {

    // MARK: Fix 1 — Default overlay capturable

    func testOverlayCapturableDefaultsToTrueAndHonorsOptOut() {
        let defaultCfg = EnvConfig(values: [:])
        XCTAssertTrue(defaultCfg.overlayCapturable, "Overlay should be capturable by macOS screenshot tools by default")

        let optOutCfg = EnvConfig(values: ["SKYDIVE_OVERLAY_CAPTURABLE": "0"])
        XCTAssertFalse(optOutCfg.overlayCapturable, "SKYDIVE_OVERLAY_CAPTURABLE=0 should disable overlay capture")
    }

    // MARK: Fix 2 — sendUserText must NEVER be deleted by screenshot pruning

    func testSendUserTextNeverDeletedByScreenshotPruning() async throws {
        let recorder = OutboundRecorder()
        let cfg = EnvConfig(values: ["SKYDIVE_KEEP_SCREENSHOTS": "2"])
        let client = RealtimeClient(
            config: cfg,
            auth: AuthProvider(config: cfg),
            outboundSenderOverride: { payload in
                await recorder.append(payload)
            }
        )

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        try await client.sendUserText(
            "[Frontmost app: Microsoft Teams] 查看我teams日历周四的会议",
            attachedJPEG: fakeJPEG,
            triggerResponse: true
        )
        try await client.sendScreenAttachment(fakeJPEG, caption: "post action 1")
        try await client.sendScreenAttachment(fakeJPEG, caption: "post action 2")
        try await client.sendScreenAttachment(fakeJPEG, caption: "post action 3")

        let events = await recorder.decodedEvents()

        var userTextItemID: String?
        var createdImageIDs: [String] = []
        var deletedIDs: [String] = []
        var createResponseCount = 0

        for ev in events {
            let type = ev["type"] as? String ?? ""
            if type == "conversation.item.create",
               let item = ev["item"] as? [String: Any],
               let itemID = item["id"] as? String,
               let content = item["content"] as? [[String: Any]] {
                let contentTypes = content.compactMap { $0["type"] as? String }
                if itemID.hasPrefix("usr_") {
                    XCTAssertEqual(contentTypes, ["input_text"], "User text item must contain ONLY input_text (never merged with pruned input_image)")
                    userTextItemID = itemID
                } else if itemID.hasPrefix("img_") {
                    XCTAssertTrue(contentTypes.contains("input_image"))
                    createdImageIDs.append(itemID)
                }
            } else if type == "conversation.item.delete", let itemID = ev["item_id"] as? String {
                deletedIDs.append(itemID)
            } else if type == "response.create" {
                createResponseCount += 1
            }
        }

        let resolvedUserID = try XCTUnwrap(userTextItemID, "Expected permanent usr_* text item")
        XCTAssertEqual(createdImageIDs.count, 4, "Expected 1 initial screenshot + 3 subsequent screenshots")
        XCTAssertEqual(deletedIDs.count, 2, "With keepScreenshots=2 and 4 screenshots, oldest 2 screenshots must be pruned")
        XCTAssertEqual(deletedIDs, Array(createdImageIDs.prefix(2)))
        XCTAssertFalse(deletedIDs.contains(resolvedUserID), "User text prompt item must NEVER be deleted by screenshot pruning")
        XCTAssertEqual(createResponseCount, 1, "sendUserText(triggerResponse: true) should emit response.create once")
    }

    // MARK: Fix 3 — Frontmost app & active window constraints (anti-Dock)

    func testCloudGrounderPromptInjectsFrontmostAppWindowBoundsAndAntiDockRule() {
        let prompt = CloudGrounder.buildPrompt(
            target: "Calendar",
            width: 1280,
            height: 720,
            excludeCoords: [CGPoint(x: 416, y: 694)],
            frontmostApp: "Microsoft Teams",
            activeWindowImageRect: CGRect(x: 40, y: 30, width: 1180, height: 610)
        )
        XCTAssertTrue(prompt.contains("Active frontmost app: Microsoft Teams"))
        XCTAssertTrue(prompt.contains("x in [40, 1220], y in [30, 640]"))
        XCTAssertTrue(prompt.contains("NEVER click icons in the macOS Dock"))
        XCTAssertTrue(prompt.contains("Chinese, English, or icon-only"))
        XCTAssertTrue(prompt.contains("(416, 694)"))

        // When target explicitly names Dock, anti-Dock prohibition should relax
        let dockPrompt = CloudGrounder.buildPrompt(
            target: "macOS Dock Calendar icon",
            width: 1280,
            height: 720,
            frontmostApp: "Microsoft Teams",
            activeWindowImageRect: CGRect(x: 40, y: 30, width: 1180, height: 610)
        )
        XCTAssertFalse(dockPrompt.contains("NEVER click icons in the macOS Dock"))
    }

    func testRankOCRBlocksPrioritizesActiveWindowOverBottomDock() {
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 1280,
            imageHeight: 720
        )
        let activeWin = CGRect(x: 40, y: 30, width: 1180, height: 600)
        let inWindow = OCRBlock(text: "Calendar", imageRect: CGRect(x: 60, y: 260, width: 70, height: 22), confidence: 0.95)
        let dockBlock = OCRBlock(text: "Calendar", imageRect: CGRect(x: 400, y: 685, width: 70, height: 22), confidence: 0.99)

        // Both have identical text; active window bonus (+14) vs Dock penalty (-28) unambiguously picks in-window
        let picked = ElementGrounder.rankOCRBlocks(
            [dockBlock, inWindow],
            needle: "Calendar",
            hints: .init(),
            geo: geo,
            activeWindowImageRect: activeWin,
            fullQuery: "Calendar"
        )
        XCTAssertEqual(picked?.imageRect.minY, inWindow.imageRect.minY)

        // Explicit Dock query with bottom spatial hint still reaches Dock
        let dockPicked = ElementGrounder.rankOCRBlocks(
            [dockBlock, inWindow],
            needle: "Calendar",
            hints: ElementGrounder.parseSpatialHints("bottom Dock Calendar"),
            geo: geo,
            activeWindowImageRect: activeWin,
            fullQuery: "bottom Dock Calendar"
        )
        XCTAssertEqual(dockPicked?.imageRect.minY, dockBlock.imageRect.minY)
    }

    func testUnexpectedAppSwitchDetectionAndCoordinateExclusion() {
        var failedCoords: [String: [CGPoint]] = [:]

        // Clicking "Calendar" inside Microsoft Teams accidentally hits Dock -> switches to "日历"
        let outcome = AgentSession.evaluateClickOutcome(
            source: "cloud-vlm:gpt-5.4",
            screenPoint: CGPoint(x: 666, y: 1110),
            imagePoint: CGPoint(x: 416, y: 694),
            normalizedY: 694.0 / 720.0,
            hitDesc: "",
            screenChanged: true,
            beforeApp: "Microsoft Teams",
            afterApp: "日历",
            target: "Calendar",
            targetKey: "calendar",
            failedCoordsByTarget: &failedCoords
        )

        XCTAssertEqual(outcome["app_switched_unexpectedly"] as? Bool, true)
        XCTAssertEqual(outcome["previous_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(outcome["frontmost_app"] as? String, "日历")
        let hint = outcome["hint"] as? String ?? ""
        XCTAssertTrue(hint.contains("Microsoft Teams"))
        XCTAssertTrue(hint.contains("escalate=true"))
        XCTAssertEqual(failedCoords["calendar"]?.count, 1)
        XCTAssertEqual(failedCoords["calendar"]?.first, CGPoint(x: 416, y: 694))

        // English macOS Dock Calendar switch (same word as target, but landed in bottom Dock strip)
        XCTAssertTrue(AgentSession.isUnexpectedAppSwitch(
            beforeApp: "Microsoft Teams",
            afterApp: "Calendar",
            target: "Calendar",
            normalizedY: 0.96
        ))

        // Explicit Dock target is NOT flagged as unexpected
        XCTAssertFalse(AgentSession.isUnexpectedAppSwitch(
            beforeApp: "Microsoft Teams",
            afterApp: "Calendar",
            target: "Dock Calendar",
            normalizedY: 0.96
        ))

        // Side-by-side non-Dock window explicitly named in target is NOT flagged
        XCTAssertFalse(AgentSession.isUnexpectedAppSwitch(
            beforeApp: "Microsoft Teams",
            afterApp: "Safari",
            target: "Safari address bar",
            normalizedY: 0.10
        ))
    }

    // MARK: Batch B — Honest voice button state, AgentSession sync, MenuBar sync, AudioEngine

    @MainActor
    func testVoiceMicButtonPresentationAndTapFromComposingStartsVoice() {
        let off = VoiceMicButtonPresentation.resolve(isVoiceActive: false, isMuted: false)
        XCTAssertEqual(off.systemName, "mic")
        XCTAssertFalse(off.isLit, "Mic icon must NEVER be lit when voice recording is off")
        XCTAssertFalse(off.isMutedStyle)

        let active = VoiceMicButtonPresentation.resolve(isVoiceActive: true, isMuted: false)
        XCTAssertEqual(active.systemName, "mic.fill")
        XCTAssertTrue(active.isLit, "Mic icon must be lit when voice session is actively recording")

        let muted = VoiceMicButtonPresentation.resolve(isVoiceActive: true, isMuted: true)
        XCTAssertEqual(muted.systemName, "mic.slash.fill")
        XCTAssertFalse(muted.isLit)
        XCTAssertTrue(muted.isMutedStyle)

        // Tapping the mic button while in text composing mode MUST exit composing AND invoke onToggleVoice
        let state = AppState()
        state.isTextComposing = true
        state.isVoiceActive = false
        var releasedFocus = false
        var toggledVoice = false
        state.onReleaseFocus = { releasedFocus = true }
        state.onToggleVoice = { toggledVoice = true }

        VoiceMicButtonPresentation.handleVoiceButtonTap(state: state)
        XCTAssertFalse(state.isTextComposing)
        XCTAssertTrue(releasedFocus)
        XCTAssertTrue(toggledVoice)
    }

    @MainActor
    func testStartVoiceSessionExitsComposingAndSyncsIsVoiceActive() async {
        let state = AppState()
        state.isExpanded = false
        state.isTextComposing = true
        var focusReleased = false
        state.onReleaseFocus = { focusReleased = true }

        let mock = VoiceTestMockTransport()
        let session = AgentSession(
            state: state,
            realtime: mock,
            micPermissionHook: { true },
            audioStartHook: {}
        )

        session.startVoiceSession()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(state.isTextComposing, "startVoiceSession must exit text composing so live waveform is visible")
        XCTAssertTrue(focusReleased)
        XCTAssertTrue(state.isExpanded, "startVoiceSession must expand pill to show listening status")
        XCTAssertTrue(state.isVoiceActive)
        XCTAssertEqual(state.phase, .listening)

        // Disconnecting resets isVoiceActive
        session.dispatchEventForTesting(.disconnected(reason: "network drop"))
        XCTAssertFalse(state.isVoiceActive)
        XCTAssertEqual(state.phase, .idle)

        // Audio start error resets isVoiceActive cleanly
        let failingSession = AgentSession(
            state: state,
            realtime: VoiceTestMockTransport(),
            micPermissionHook: { true },
            audioStartHook: {
                throw NSError(domain: "TestAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "device busy"])
            }
        )
        failingSession.startVoiceSession()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(state.isVoiceActive, "Audio start failure must reset isVoiceActive to false")
        XCTAssertEqual(state.phase, .idle)
    }

    @MainActor
    func testMenuBarVoiceItemTracksIsVoiceActiveAndMuted() async {
        _ = NSApplication.shared
        let state = AppState()
        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})

        XCTAssertEqual(menuBar.voiceMenuState, .off)
        XCTAssertTrue((menuBar.voiceMenuTitle ?? "").contains("已关闭"))

        state.isVoiceActive = true
        state.isMuted = false
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(menuBar.voiceMenuState, .on)
        XCTAssertTrue((menuBar.voiceMenuTitle ?? "").contains("已开启"))

        state.isMuted = true
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(menuBar.voiceMenuState, .on)
        XCTAssertTrue((menuBar.voiceMenuTitle ?? "").contains("静音"))

        state.isVoiceActive = false
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(menuBar.voiceMenuState, .off)
    }

    func testAudioCaptureEngineInitialAndStoppedState() {
        let engine = AudioCaptureEngine()
        XCTAssertFalse(engine.running)
        engine.stop()
        XCTAssertFalse(engine.running)
    }

    // MARK: Batch C — Enter copy wording

    @MainActor
    func testComposingStatusUsesEnterInsteadOfReturn() {
        let state = AppState()
        state.applyDemoState(variant: "composing")
        XCTAssertTrue(state.statusText.contains("Enter"))
        XCTAssertFalse(state.statusText.contains("Return"))
    }

    // MARK: Batch D — Borderless orb, top-left close button & Dock lifecycle

    @MainActor
    func testCollapsedOrbHasNoDarkPlatterAndTopLeftCloseHidesOverlay() {
        _ = NSApplication.shared
        XCTAssertFalse(CollapsedOrbStyle.usesDarkPlatter, "Collapsed fluid orb must float cleanly without a dark circular platter")
        XCTAssertGreaterThanOrEqual(CollapsedOrbStyle.orbDimension, 58)
        XCTAssertEqual(CollapsedOrbStyle.closeButtonDimension, 18)

        let state = AppState()
        state.isExpanded = false
        let controller = ComposerPanelController(state: state)
        state.onDismissOverlay = { [weak controller] in
            controller?.hide()
        }

        controller.show()
        XCTAssertTrue(controller.isPanelVisible)

        CollapsedOrbStyle.handleCloseTap(state: state)
        XCTAssertFalse(controller.isPanelVisible, "Clicking top-left '×' should hide the floating orb overlay")

        // Dock reopen brings the hidden overlay back cleanly
        XCTAssertEqual(AppLifecycle.activationPolicy, .regular, "App must appear in the macOS Dock like native Skydive")
        AppLifecycle.handleDockReopen(state: state, composerPanel: controller)
        XCTAssertTrue(controller.isPanelVisible, "Clicking Dock icon must resurface the hidden overlay")

        // Clicking Dock icon while collapsed expands the pill
        state.isExpanded = false
        AppLifecycle.handleDockReopen(state: state, composerPanel: controller)
        XCTAssertTrue(state.isExpanded)

        controller.hide()
    }

    func testBuildSwiftAppScriptOmitsLSUIElementForDockVisibility() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .deletingLastPathComponent() // repo root
        let scriptURL = repoRoot.appendingPathComponent("scripts/build_swift_app.sh")
        let content = try String(contentsOf: scriptURL, encoding: .utf8)
        XCTAssertFalse(content.contains("LSUIElement"), "Info.plist in build_swift_app.sh must not set LSUIElement so app appears in Dock")
        XCTAssertTrue(content.contains("CFBundleIconFile"))
    }

    // MARK: Overlapping Voice Turns — Guard against "Conversation already has an active response"

    private static func makeMinimalTestFrame() throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cg = ctx.makeImage() else {
            throw NSError(domain: "StabilityAndUXFixesTests", code: 1)
        }
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 32,
            imageHeight: 32,
            backingScaleFactor: 1.0
        )
        return CapturedFrame(
            cgImage: cg,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 128, count: 64),
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: 1
        )
    }

    @MainActor
    func testOverlappingSpeechStoppedCancelsActiveResponseAndDefersCreateUntilResponseDone() async throws {
        let frame = try Self.makeMinimalTestFrame()

        // Case A: `.responseDone` for cancelled Turn 1 arrives AFTER overlapping Turn 2 & Turn 3 `speechStopped`.
        let mock = VoiceTestMockTransport()
        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "voicelive",
            "SKYDIVE_VISION_TIERED": "0"
        ])
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: mock,
            taskStore: store,
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1234) }
        )

        // Turn 1 starts and enters responseInFlight == true
        session.dispatchEventForTesting(.speechStopped)
        for _ in 0..<50 {
            if await mock.createCount == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let createAfterTurn1 = await mock.createCount
        XCTAssertEqual(createAfterTurn1, 1)
        session.dispatchEventForTesting(.responseCreated)

        // Turn 2 overlaps while Turn 1 response is STILL active (no `.responseDone` yet)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        for _ in 0..<50 {
            if await mock.cancelCount == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Let Turn 2's activeTurnTask finish frame attachment and reach the deferral guard
        try await Task.sleep(nanoseconds: 40_000_000)

        let cancelAfterTurn2 = await mock.cancelCount
        let createBeforeDone = await mock.createCount
        let overlappedBeforeDone = await mock.overlappedCreateDetected
        XCTAssertEqual(cancelAfterTurn2, 1, "Overlapping speechStopped must cancel the active response")
        XCTAssertEqual(createBeforeDone, 1, "Must NOT call createResponse() while prior response is still active")
        XCTAssertFalse(overlappedBeforeDone, "Must never trigger concurrent response.create")

        // Turn 3 also overlaps before Turn 1's `.responseDone` arrives -> must coalesce without issuing createResponse
        session.dispatchEventForTesting(.speechStopped)
        for _ in 0..<50 {
            if await mock.cancelCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        let createAfterTurn3Overlap = await mock.createCount
        XCTAssertEqual(createAfterTurn3Overlap, 1, "Multiple overlapping speechStopped events must stay deferred until .responseDone")

        // Now Turn 1's `.responseDone` arrives -> exactly ONE deferred `createResponse()` fires
        await mock.markResponseClosed()
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<50 {
            if await mock.createCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let createAfterDone = await mock.createCount
        let overlappedAfterDone = await mock.overlappedCreateDetected
        XCTAssertEqual(createAfterDone, 2, "Exactly one deferred createResponse() must fire once prior response finishes")
        XCTAssertFalse(overlappedAfterDone, "Server must never see overlapping createResponse calls")

        // Turn 3 completes normally
        await mock.markResponseClosed()
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 30_000_000)
        let finalCreateCount = await mock.createCount
        XCTAssertEqual(finalCreateCount, 2)

        // Case B: `.responseDone` arrives IMMEDIATELY inside `cancelResponse()` before Turn 2 finishes frame prep.
        let fastCancelMock = VoiceTestMockTransport()
        await fastCancelMock.setEmitResponseDoneOnCancel(true)
        let stateB = AppState()
        let storeB = try TaskStore(inMemory: true)
        let sessionB = AgentSession(
            state: stateB,
            config: cfg,
            realtime: fastCancelMock,
            taskStore: storeB,
            autoSessionRecording: false,
            captureFrameHook: { _ in
                try? await Task.sleep(nanoseconds: 25_000_000)
                return frame
            },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1234) }
        )
        await sessionB.wireRealtimeEventsForTesting()

        sessionB.dispatchEventForTesting(.speechStopped)
        for _ in 0..<50 {
            if await fastCancelMock.createCount == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let fastCreate1 = await fastCancelMock.createCount
        XCTAssertEqual(fastCreate1, 1)

        // Overlapping turn triggers cancelResponse() which immediately emits .responseDone before capture finishes
        sessionB.dispatchEventForTesting(.speechStopped)
        for _ in 0..<80 {
            if await fastCancelMock.createCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let fastCancelCount = await fastCancelMock.cancelCount
        let fastCreate2 = await fastCancelMock.createCount
        let fastOverlapped = await fastCancelMock.overlappedCreateDetected
        XCTAssertEqual(fastCancelCount, 1)
        XCTAssertEqual(fastCreate2, 2, "When cancelled response closes mid-prep, new turn must proceed cleanly to createResponse()")
        XCTAssertFalse(fastOverlapped)
    }
}
