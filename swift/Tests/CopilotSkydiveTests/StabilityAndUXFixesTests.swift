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

    // MARK: Fix 3 — Safety policy & Dock geometry guard

    func testSafetyPolicyBlocksDestructiveShortcutsAndAllowsSafeCommands() {
        let blocked = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+option+esc")
        XCTAssertNotNil(SkydiveActions.evaluateSafetyPolicy(for: blocked))

        let lockScreen = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+ctrl+q")
        XCTAssertNotNil(SkydiveActions.evaluateSafetyPolicy(for: lockScreen))

        let safeCopy = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+c")
        XCTAssertNil(SkydiveActions.evaluateSafetyPolicy(for: safeCopy))

        // Explicit Dock geometry guard
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 70, width: 1440, height: 805)
        XCTAssertTrue(ActionGate.isPointInSystemDock(CGPoint(x: 720, y: 880), screenFrame: screen, visibleFrame: visible))
        XCTAssertFalse(ActionGate.isPointInSystemDock(CGPoint(x: 720, y: 400), screenFrame: screen, visibleFrame: visible))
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

        // 2-State B1 Crystal Orb hover tooltips (including Muted cue and double-Esc Working interrupt)
        let listeningHover = SkydiveOrbHoverPresentation.resolve(for: .listening, isMuted: false)
        XCTAssertEqual(listeningHover.systemName, "stop.fill")
        XCTAssertTrue(listeningHover.helpText.contains("停止语音"))

        let mutedHover = SkydiveOrbHoverPresentation.resolve(for: .listening, isMuted: true)
        XCTAssertEqual(mutedHover.systemName, "stop.fill")
        XCTAssertTrue(mutedHover.helpText.contains("静音"))

        let workingHover = SkydiveOrbHoverPresentation.resolve(for: .working)
        XCTAssertEqual(workingHover.systemName, "stop.fill")
        XCTAssertTrue(
            workingHover.helpText.contains("(双击 Esc)"),
            "Working tooltip must advertise double-Esc background interrupt rather than single Esc"
        )
    }

    @MainActor
    func testStartVoiceSessionExitsComposingAndSyncsIsVoiceActive() async {
        let state = AppState()
        state.isExpanded = false
        state.isTextComposing = true
        var focusReleased = false
        state.onReleaseFocus = { focusReleased = true }

        let mock = VoiceTestMockTransport()
        let session = DesktopSession(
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
        let failingSession = DesktopSession(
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
        XCTAssertTrue(CollapsedOrbStyle.showsCloseButtonOnlyOnHover, "Top-left close button must stay hidden until hovered")
        XCTAssertFalse(CollapsedOrbStyle.shouldShowCloseButton(isOrbHovering: false, isCloseHovering: false))
        XCTAssertTrue(CollapsedOrbStyle.shouldShowCloseButton(isOrbHovering: true, isCloseHovering: false))
        XCTAssertTrue(CollapsedOrbStyle.shouldShowCloseButton(isOrbHovering: false, isCloseHovering: true))
        XCTAssertTrue(CollapsedOrbStyle.shouldShowCloseButton(isOrbHovering: true, isCloseHovering: true))

        let state = AppState()
        state.isExpanded = false
        let controller = ComposerPanelController(state: state)
        XCTAssertTrue(controller.panelAcceptsMouseMovedEvents, "FloatingKeyPanel must accept mouse-moved events for hover reveal while unfocused")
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
}
