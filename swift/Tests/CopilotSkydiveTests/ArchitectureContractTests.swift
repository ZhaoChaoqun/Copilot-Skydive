import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Private Deterministic Fixtures

private final class ContractLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class ContractStubSpeechDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "contract_stub_silero"
    private let lock = NSLock()
    private var probabilities: [Float?]
    private(set) var evaluateCount = 0

    init(probabilities: [Float?]) {
        self.probabilities = probabilities
    }

    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.lock()
        defer { lock.unlock() }
        evaluateCount += 1
        guard !probabilities.isEmpty else {
            return SpeechActivityEvaluation(probability: 0.0, isSpeech: false, inferenceMs: 0.1, detectorName: name)
        }
        guard let prob = probabilities.removeFirst() else {
            return nil
        }
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(
            probability: prob,
            isSpeech: prob >= threshold,
            inferenceMs: 0.1,
            detectorName: name
        )
    }

    func reset() {}
}

private actor ContractMockRealtimeTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var syncGeometryCount = 0
    private(set) var resetCount = 0
    private(set) var sentTexts: [String] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}

    func resetConversation(rotateCacheKey: Bool) async {
        resetCount += 1
    }

    @discardableResult
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        syncGeometryCount += 1
        return 1024
    }
}

// MARK: - Architecture Contract Test Suites

final class ArchitectureContractTests: XCTestCase {

    // MARK: - Shared Helpers

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.contract.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSolidFrame(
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

    private func makeSinePCM16(durationMs: Int = 40, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 300.0 * Double(i) / Double(sampleRate)
            let value = peakAmplitude * sin(phase)
            let sample = Int16(clamping: Int((value * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - Contract 1: Overlay Panel Click-Through & Sharing Type

    @MainActor
    func testContract1NonInputOverlayPanelsEnforceClickThroughNonActivatingAndSharingType() throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let expectedDefaultSharing: NSWindow.SharingType = EnvConfig.shared.overlayCapturable ? .readOnly : .none

        let canvasController = DesktopCanvasPanelController(state: state)
        let narrationController = NarrationCapsulePanelController(state: state)
        let cursorController = AgentCursorPanelController(state: state)
        let composerController = ComposerPanelController(state: state)

        let nonInputPanels: [(name: String, panel: NSPanel)] = [
            ("DesktopCanvas.InkOverlayPanel", canvasController.inkOverlayPanelForTesting),
            ("NarrationCapsule.MainPanel", narrationController.mainPanelForTesting),
            ("AgentCursor.Panel", cursorController.panelForTesting),
            ("AgentCursor.UserCursorAnchorPanel", cursorController.anchorPanelForTesting),
            ("Composer.StatusPillPanel", composerController.statusPillPanelForTesting),
            ("Composer.FlightCarrierPanel", composerController.flightCarrierPanelForTesting),
        ]

        for entry in nonInputPanels {
            XCTAssertTrue(
                entry.panel.ignoresMouseEvents,
                "\(entry.name) must remain 100% click-through (`ignoresMouseEvents == true`)"
            )
            XCTAssertTrue(
                entry.panel.styleMask.contains(.nonactivatingPanel),
                "\(entry.name) must use `.nonactivatingPanel` style mask"
            )
            XCTAssertTrue(
                entry.panel.styleMask.contains(.borderless),
                "\(entry.name) must use `.borderless` style mask"
            )
            XCTAssertFalse(entry.panel.canBecomeKey, "\(entry.name) must never become key window")
            XCTAssertFalse(entry.panel.canBecomeMain, "\(entry.name) must never become main window")
            XCTAssertFalse(entry.panel.isOpaque, "\(entry.name) must be transparent")
            XCTAssertFalse(entry.panel.hidesOnDeactivate, "\(entry.name) must remain visible across app switches")
            XCTAssertTrue(
                entry.panel.collectionBehavior.contains(.stationary),
                "\(entry.name) must include `.stationary` so Exposé / hotkey show_desktop never hides it off-screen"
            )
            XCTAssertEqual(
                entry.panel.level,
                xctestHiddenOverlayWindowLevel,
                "\(entry.name) must drop below desktop wallpaper under XCTest so `swift test` renders zero pixels over live desktop"
            )
            XCTAssertTrue(
                entry.panel.isExcludedFromWindowsMenu,
                "\(entry.name) must be excluded from Windows menu under XCTest"
            )
            XCTAssertEqual(
                entry.panel.sharingType,
                expectedDefaultSharing,
                "\(entry.name) sharingType must match applyOverlaySharingType(to:) policy"
            )
        }

        // All interactive floating overlay panels (4 Composer panels + Narration close + InkClose) must include
        // `.stationary` (Show Desktop / Exposé immunity) and stay hidden below desktop wallpaper under XCTest.
        let stationaryOverlayPanels: [(name: String, panel: NSPanel)] = [
            ("Composer.MainPanel", composerController.composerPanelForTesting),
            ("Composer.StatusPillPanel", composerController.statusPillPanelForTesting),
            ("Composer.StatusControlsPanel", composerController.statusControlsPanelForTesting),
            ("Composer.FlightCarrierPanel", composerController.flightCarrierPanelForTesting),
            ("NarrationCapsule.CloseButtonPanel", narrationController.closeButtonPanelForTesting),
            ("DesktopCanvas.InkClosePanel", canvasController.inkClosePanelForTesting),
        ]
        for entry in stationaryOverlayPanels {
            XCTAssertTrue(
                entry.panel.collectionBehavior.contains(.stationary),
                "\(entry.name) must set `.stationary` so `hotkey show_desktop` / Exposé never banishes it off-screen"
            )
            XCTAssertTrue(entry.panel.collectionBehavior.contains(.canJoinAllSpaces))
            XCTAssertTrue(entry.panel.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertEqual(
                entry.panel.level,
                xctestHiddenOverlayWindowLevel,
                "\(entry.name) must stay below desktop wallpaper under XCTest so tests render zero pixels over the live desktop"
            )
            XCTAssertTrue(entry.panel.isExcludedFromWindowsMenu)
        }

        // Verify production vs XCTest level resolution & focus-protection contracts explicitly.
        XCTAssertTrue(isRunningUnderXCTest)
        XCTAssertFalse(
            ExternalAppTracker.shared.reactivateLastExternalApp(),
            "reactivateLastExternalApp() must be a no-op under XCTest so tests never steal focus"
        )
        XCTAssertEqual(resolveOverlayWindowLevel(.floating, underXCTest: false), .floating)
        XCTAssertEqual(resolveOverlayWindowLevel(.statusBar, underXCTest: false), .statusBar)
        XCTAssertEqual(resolveOverlayWindowLevel(.screenSaver, underXCTest: false), .screenSaver)
        XCTAssertEqual(resolveOverlayWindowLevel(.floating, underXCTest: true), xctestHiddenOverlayWindowLevel)
        XCTAssertEqual(resolveOverlayWindowLevel(.statusBar, underXCTest: true), xctestHiddenOverlayWindowLevel)
        XCTAssertEqual(resolveOverlayWindowLevel(.screenSaver, underXCTest: true), xctestHiddenOverlayWindowLevel)

        // Tight interactive Stop/Unmute controls panel must remain strictly non-activating & non-key.
        let controlsPanel = composerController.statusControlsPanelForTesting
        XCTAssertFalse(controlsPanel.ignoresMouseEvents, "Status controls panel must accept Stop/Unmute button clicks")
        XCTAssertTrue(controlsPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(controlsPanel.styleMask.contains(.borderless))
        XCTAssertFalse(controlsPanel.canBecomeKey)
        XCTAssertFalse(controlsPanel.canBecomeMain)
        XCTAssertFalse(controlsPanel.isOpaque)
        XCTAssertFalse(controlsPanel.hidesOnDeactivate)
        XCTAssertEqual(controlsPanel.sharingType, expectedDefaultSharing)

        // Verify configureBasePanel enforces click-through + non-activating + sharing type on a fresh panel.
        let probePanel = InteractiveOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DesktopCanvasPanelController.configureBasePanel(
            probePanel,
            ignoresMouseEvents: true,
            movableByBackground: false
        )
        XCTAssertTrue(probePanel.ignoresMouseEvents)
        XCTAssertFalse(probePanel.acceptsMouseMovedEvents)
        XCTAssertFalse(probePanel.isMovableByWindowBackground)
        XCTAssertTrue(probePanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(probePanel.canBecomeKey)
        XCTAssertFalse(probePanel.canBecomeMain)
        XCTAssertEqual(probePanel.sharingType, expectedDefaultSharing)

        // Verify applyOverlaySharingType maps SKYDIVE_OVERLAY_CAPTURABLE=0 -> .none and default/1 -> .readOnly.
        applyOverlaySharingType(to: probePanel, config: EnvConfig(values: ["SKYDIVE_OVERLAY_CAPTURABLE": "0"]))
        XCTAssertEqual(probePanel.sharingType, .none, "SKYDIVE_OVERLAY_CAPTURABLE=0 must enforce .none sharing type")

        applyOverlaySharingType(to: probePanel, config: EnvConfig(values: ["SKYDIVE_OVERLAY_CAPTURABLE": "1"]))
        XCTAssertEqual(probePanel.sharingType, .readOnly, "SKYDIVE_OVERLAY_CAPTURABLE=1 must enforce .readOnly sharing type")

        applyOverlaySharingType(to: probePanel, config: EnvConfig(values: [:]))
        XCTAssertEqual(probePanel.sharingType, .readOnly, "Default overlay sharing policy is .readOnly (PID excluded via SCContentFilter)")
    }

    // MARK: - Contract 2: Multi-Display Display 1 -> Display 2 -> Display 1 Zero-Resurrection

    @MainActor
    func testContract2MultiDisplayRoundTripZeroResurrectionForShapePenLabelAndPlatter() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 101
        let display2ID: CGDirectDisplayID = 202
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        let frame1 = try makeSolidFrame(displayID: display1ID, screenRect: display1Rect, luminance: 0.2)
        let frame2 = try makeSolidFrame(displayID: display2ID, screenRect: display2Rect, luminance: 0.8)
        let activeFrameBox = ContractLockedBox<CapturedFrame>(frame1)

        let session = DesktopSession(
            state: state,
            realtime: ContractMockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in activeFrameBox.value })
        )

        // Step 1: Capture Display 1 and create all 4 overlay primitive categories + 1 survivor.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 80,80,260,220 red id d1_box", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink pen cyan 4 120,300 280,360", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 360,140 white id d1_label : Dismiss Me Label", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 360,240:Dismiss Me Pill", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 520,120,780,260 id d1_platter", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("circle 960,480,55 green id d1_survivor", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let penShape = try XCTUnwrap(state.drawnShapes.first(where: { $0.kind == .pen }))
        let penSyncID = try XCTUnwrap(penShape.shapeID)
        let inkPill = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Dismiss Me Pill" }))
        XCTAssertTrue(state.drawnShapes.contains(where: { $0.shapeID == "d1_box" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "d1_label" }))
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "d1_platter" }))

        // Step 2: Dismiss all 4 overlay primitives on Display 1 via the UI callbacks.
        state.onShapeGroupDismissed?(Set(["d1_box", penSyncID]))

        _ = state.removeFloatingLabel(id: "d1_label")
        state.onFloatingLabelDismissed?("d1_label")
        _ = state.removeFloatingLabel(id: inkPill.id)
        state.onFloatingLabelDismissed?(inkPill.id)

        XCTAssertTrue(state.removeGlassPlatter(id: "d1_platter", desktopBounds: display1Rect))

        // Verify immediate removal on Display 1 before display switch.
        XCTAssertFalse(state.drawnShapes.contains(where: { $0.shapeID == "d1_box" || $0.shapeID == penSyncID }))
        XCTAssertTrue(state.floatingLabels.isEmpty)
        XCTAssertTrue(state.glassPlatters.isEmpty)
        XCTAssertEqual(state.drawnShapes.compactMap(\.shapeID), ["d1_survivor"])

        // Step 3: Switch to Display 2 and place an independent Display 2 overlay.
        activeFrameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,320,240 blue id d2_keep", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.activeCapturedDisplayID, display2ID)
        XCTAssertEqual(state.shapes(forDisplay: display2ID).compactMap(\.shapeID), ["d2_keep"])
        XCTAssertEqual(state.shapes(forDisplay: display1ID).compactMap(\.shapeID), ["d1_survivor"])

        // Step 4: Switch BACK to Display 1 and confirm ZERO resurrection across all 4 dismissed items.
        activeFrameBox.value = frame1
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.activeCapturedDisplayID, display1ID)
        XCTAssertFalse(
            state.drawnShapes.contains(where: { $0.shapeID == "d1_box" }),
            "Dismissed vector shape must never resurrect after Display 1 -> Display 2 -> Display 1"
        )
        XCTAssertFalse(
            state.drawnShapes.contains(where: { $0.kind == .pen || $0.shapeID == penSyncID }),
            "Dismissed ink pen stroke must never resurrect after Display 1 -> Display 2 -> Display 1"
        )
        XCTAssertTrue(
            state.floatingLabels.isEmpty,
            "Dismissed floating label and ink text1 pill must never resurrect after Display 1 -> Display 2 -> Display 1"
        )
        XCTAssertTrue(
            state.glassPlatters.isEmpty,
            "Dismissed glass platter must never resurrect after Display 1 -> Display 2 -> Display 1"
        )
        XCTAssertEqual(state.shapes(forDisplay: display1ID).compactMap(\.shapeID), ["d1_survivor"])
        XCTAssertEqual(state.shapes(forDisplay: display2ID).compactMap(\.shapeID), ["d2_keep"])
        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: display1ID).map(\.id), ["d1_survivor"])
        XCTAssertTrue(session.inkLayer.strokes(forDisplay: display1ID).isEmpty)
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1ID).isEmpty)
        XCTAssertEqual(session.drawingOverlay.drawings(forDisplay: display2ID).map(\.id), ["d2_keep"])
    }

    // MARK: - Contract 3: System Prompt Semantic Invariants

    func testContract3SystemPromptExamplesRoundTripAppAgnosticPrincipleBatchingAndZeroTTS() throws {
        let disallowedAppOrGameNames = [
            "Teams", "2048", "Slack", "Chrome", "Safari", "WeChat", "Discord",
            "Tetris", "Snake", "Wordle", "Outlook", "Messages", "WhatsApp",
            "Firefox", "Finder", "VSCode", "Terminal.app", "iTerm",
            "SketchUp", "SkyDev", "Scar Dark"
        ]
        let forbiddenMagicBatchQuotas = ["1–4", "1-4", "3–6", "3-6", "6–10", "6-10"]
        let forbiddenTTSPhrases = [
            "speak aloud", "text-to-speech", "audio output", "play audio", "voice reply"
        ]

        let replyConfig = SkydiveSystemPrompt.SessionConfiguration(
            commandFormat: .reply,
            displayPointsPerPixel: 1.0,
            pictureWidth: 1056,
            pictureHeight: 720
        )
        let appActionConfig = SkydiveSystemPrompt.SessionConfiguration(
            commandFormat: .appAction,
            displayPointsPerPixel: 1.0,
            pictureWidth: 1056,
            pictureHeight: 720
        )

        for (format, config) in [(SkydiveSystemPrompt.CommandFormat.reply, replyConfig), (.appAction, appActionConfig)] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(config: config)

            // 1. Zero hardcoded app/game names.
            for forbidden in disallowedAppOrGameNames {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(forbidden),
                    "Prompt (\(format.rawValue)) must remain 100% app-agnostic and never mention '\(forbidden)'"
                )
            }

            // 2. Zero hardcoded magic step-count quotas; principle-based throughput + boundary guidance present.
            for quota in forbiddenMagicBatchQuotas {
                XCTAssertFalse(
                    prompt.contains(quota),
                    "Prompt (\(format.rawValue)) must not contain magic batch quota '\(quota)'"
                )
            }
            XCTAssertTrue(
                prompt.contains("outcomes are predictable from the current screenshot")
                    && prompt.contains("batch aggressively during continuous keyboard-driven tasks")
                    && prompt.contains("focus change")
                    && prompt.contains("consecutive visual no-ops"),
                "Prompt (\(format.rawValue)) must encode the throughput batching principle"
            )
            XCTAssertTrue(
                prompt.contains("unseen UI state")
                    && prompt.contains("app/dialog/modal/irreversible boundary")
                    && prompt.contains("high outcome uncertainty"),
                "Prompt (\(format.rawValue)) must encode the boundary continuation principle"
            )
            XCTAssertTrue(
                prompt.contains("whenever the user asks for faster execution")
                    && !prompt.contains("ONLY when transitions are predictable and deterministic")
                    && !prompt.contains("NEVER emit long blind bursts"),
                "Prompt (\(format.rawValue)) must preserve fast aggressive keyboard batching for continuous tasks and speed-up requests without over-tight burst clamps"
            )

            // 3. Zero TTS instructions.
            XCTAssertTrue(
                prompt.contains("(no TTS)"),
                "Prompt (\(format.rawValue)) must explicitly reinforce silent visual output (no TTS)"
            )
            for ttsPhrase in forbiddenTTSPhrases {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(ttsPhrase),
                    "Prompt (\(format.rawValue)) must not contain TTS instruction '\(ttsPhrase)'"
                )
            }

            // 4. App-agnostic self-identity ASR homophone guidance.
            XCTAssertTrue(
                prompt.contains("You are Skydive (Copilot Skydive)")
                    && prompt.contains("ASR often mishears your product name `Skydive`")
                    && prompt.contains("interpret those phonetic mishearings as `Skydive` rather than an unrelated application"),
                "Prompt (\(format.rawValue)) must include app-agnostic self-identity ASR homophone guidance"
            )
        }

        // 4. Every command line inside `## Examples` must round-trip cleanly through `ReplyStreamParser`.
        let replyPrompt = SkydiveSystemPrompt.buildSessionPrompt(config: replyConfig)
        let examplesStart = try XCTUnwrap(replyPrompt.range(of: "## Examples\n"))
        let cursorSectionStart = try XCTUnwrap(replyPrompt.range(of: "\n\n## Cursor motion"))
        let examplesBody = String(replyPrompt[examplesStart.upperBound..<cursorSectionStart.lowerBound])

        let pictureBounds = DesktopCommandSyntax.PictureBounds(
            width: Double(replyConfig.pictureWidth),
            height: Double(replyConfig.pictureHeight)
        )
        let knownNarrationLines: Set<String> = ["Opening the app."]
        var parsedCommandKinds: [SkydiveAppEvent.Command.Kind] = []
        var parsedNarrationCount = 0

        for rawLine in examplesBody.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasSuffix(":") {
                // Example caption heading (e.g. "Launch a known app (continue — no `stop`):").
                continue
            }
            var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
            var events = parser.feed(line + "\n")
            events.append(contentsOf: parser.finish())

            if knownNarrationLines.contains(line) {
                XCTAssertEqual(events.count, 1)
                if case .proseLine(let text) = events.first {
                    XCTAssertEqual(text, line)
                    parsedNarrationCount += 1
                } else {
                    XCTFail("Expected narration line '\(line)' to parse as .proseLine, got \(events)")
                }
            } else {
                XCTAssertEqual(
                    events.count,
                    1,
                    "Example command line '\(line)' should produce exactly one parsed event, got \(events)"
                )
                if case .command(let cmd) = events.first {
                    parsedCommandKinds.append(cmd.kind)
                } else {
                    XCTFail("Example command line '\(line)' failed to parse cleanly as .command: \(events)")
                }
            }
        }

        XCTAssertEqual(parsedNarrationCount, 0, "Action-first default examples must omit trailing narration noise")
        XCTAssertGreaterThanOrEqual(parsedCommandKinds.count, 15, "Expected full command coverage in ## Examples")
        let expectedKinds: Set<SkydiveAppEvent.Command.Kind> = [
            .hotkey, .sleep, .text, .press, .move, .click, .stop, .box, .ink
        ]
        XCTAssertTrue(
            expectedKinds.isSubset(of: Set(parsedCommandKinds)),
            "## Examples should cover canonical verbs; parsed: \(Set(parsedCommandKinds))"
        )
        XCTAssertFalse(
            parsedCommandKinds.contains(.annotationsClear),
            "## Examples must teach named ink text1 id replacement, never bare clear"
        )
    }

    // MARK: - Contract 4: Non-1.0 ptScale = 2.0 & Realistic Mic Floor (0.002)

    @MainActor
    func testContract4InkTextAndLabelScalingAtPtScale2NeverDoubleScales() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame(
            displayID: 101,
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720,
            luminance: 0.15
        )
        let session = DesktopSession(
            state: state,
            realtime: ContractMockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 320,180:Scaled Pill", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 640,360 white size 14 id explicit_lbl : Explicit Size", pictureBounds: bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 640,432 white id bare_lbl : Native Bare", pictureBounds: bounds)
        )

        // Sync repeatedly to guarantee scaling is single-pass and idempotent (zero double-scaling).
        for _ in 0..<4 {
            session.syncDrawingOverlayToAppStateForTesting()
        }

        let inkLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Scaled Pill" }))
        XCTAssertEqual(inkLabel.fontSize, 40.0, accuracy: 0.5, "20px * ptScale(2.0) must equal 40pt (never double-scaled to 80pt)")
        XCTAssertEqual(inkLabel.x, 320.0 / 1280.0, accuracy: 0.001, "Normalized X must stay 0.25 without double-scaling")
        XCTAssertEqual(inkLabel.y, 180.0 / 720.0, accuracy: 0.001, "Normalized Y must stay 0.25 without double-scaling")

        let explicitLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "explicit_lbl" }))
        XCTAssertEqual(explicitLabel.fontSize, 28.0, accuracy: 0.5, "Explicit label 14px * ptScale(2.0) must equal 28pt")
        XCTAssertEqual(explicitLabel.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(explicitLabel.y, 0.5, accuracy: 0.001)

        let bareLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.id == "bare_lbl" }))
        XCTAssertEqual(bareLabel.fontSize, 17.0, accuracy: 0.5, "Bare label without explicit size must stay native 17pt")
    }

    func testContract4HybridVADRejectsRealisticMicFloorAndFarFieldWhileCommittingNearFieldSingleSyllable() {
        let floorChunk = makeSinePCM16(durationMs: 40, targetRMS: 0.002)
        let farFieldChunk = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
        let mediumFarChunk = makeSinePCM16(durationMs: 40, targetRMS: 0.012)
        let nearFieldChunk = makeSinePCM16(durationMs: 40, targetRMS: 0.06)

        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: floorChunk).rms, 0.002, accuracy: 0.0005)
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: farFieldChunk).rms, 0.008, accuracy: 0.0005)
        XCTAssertEqual(HybridVoiceActivityDetector.computeEnergy(pcm16Data: nearFieldChunk).rms, 0.06, accuracy: 0.002)

        // Probabilities consumed once audio passes the neural onset RMS floor (medium-far + near-field tests):
        // - Medium-far (5 speech frames + 5 trailing floor frames)
        // - Near-field single-syllable (3 speech frames = 120ms + 5 trailing floor frames = 200ms)
        var probs: [Float?] = []
        probs.append(contentsOf: Array(repeating: 0.90, count: 5))
        probs.append(contentsOf: Array(repeating: 0.05, count: 5))
        probs.append(contentsOf: Array(repeating: 0.94, count: 3))
        probs.append(contentsOf: Array(repeating: 0.05, count: 5))
        let detector = ContractStubSpeechDetector(probabilities: probs)

        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 200,
            preRollChunks: 2,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: HybridVoiceActivityDetector.Configuration.defaultSileroRMSPreGateThreshold,
            minUtterancePeakRMS: HybridVoiceActivityDetector.Configuration.defaultMinUtterancePeakRMS
        )
        let vad = HybridVoiceActivityDetector(configuration: vadCfg, speechDetector: detector)

        // 1. Realistic Mac mic floor (0.002) and far-field (0.008) must never trigger onset or commit.
        for _ in 0..<5 {
            let d = vad.process(floorChunk)
            XCTAssertFalse(d.didStartSpeech)
            XCTAssertFalse(d.shouldCommit)
        }
        for _ in 0..<6 {
            let d = vad.process(farFieldChunk)
            XCTAssertFalse(d.didStartSpeech, "Far-field 0.008 RMS must stay below neural onset floor")
            XCTAssertFalse(d.shouldCommit)
        }
        XCTAssertEqual(detector.evaluateCount, 0, "0.002 floor and 0.008 far-field should bypass CoreML Silero completely")

        // 2. Medium-far (0.012 >= onset floor, < 0.015 minUtterancePeakRMS) must reject as far-field before commit.
        for _ in 0..<5 {
            _ = vad.process(mediumFarChunk)
        }
        var farFieldEnd: HybridVoiceActivityDetector.Decision?
        for _ in 0..<5 {
            let d = vad.process(floorChunk)
            if d.didEndSpeech { farFieldEnd = d }
        }
        XCTAssertEqual(farFieldEnd?.shouldCommit, false)
        XCTAssertEqual(farFieldEnd?.shouldClearBuffer, true)
        XCTAssertEqual(farFieldEnd?.rejectedAsFarField, true)

        // 3. Near-field single-syllable speech (120ms @ peakRMS = 0.06) + 200ms floor must commit cleanly.
        var sawStart = false
        for _ in 0..<3 {
            let d = vad.process(nearFieldChunk)
            if d.didStartSpeech { sawStart = true }
        }
        XCTAssertTrue(sawStart, "Near-field 0.06 RMS single-syllable speech must trigger onset")

        var nearFieldEnd: HybridVoiceActivityDetector.Decision?
        for _ in 0..<5 {
            let d = vad.process(floorChunk)
            if d.didEndSpeech { nearFieldEnd = d }
        }
        XCTAssertEqual(nearFieldEnd?.shouldCommit, true, "Near-field single-syllable speech must commit")
        XCTAssertEqual(nearFieldEnd?.rejectedAsFarField, false)
        XCTAssertEqual(nearFieldEnd?.utteranceMetrics?.peakRMS ?? 0, 0.06, accuracy: 0.003)
    }

    // MARK: - Contract 5: Single-Source Architectural Guards

    @MainActor
    func testContract5SessionCaptureCoordinatorPublishesDisplayIDOnlyAfterOverlayAndGeometrySync() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 101
        let display2ID: CGDirectDisplayID = 202
        let display1Bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display2Bounds = CGRect(x: 1440, y: 0, width: 2560, height: 1440)

        let frame1 = try makeSolidFrame(displayID: display1ID, screenRect: display1Bounds, luminance: 0.9)
        let frame2 = try makeSolidFrame(displayID: display2ID, screenRect: display2Bounds, luminance: 0.1)
        let nextFrameBox = ContractLockedBox<CapturedFrame?>(frame1)

        let session = DesktopSession(
            state: state,
            realtime: ContractMockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in nextFrameBox.value })
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        // Seed Display 1 & Display 2 overlays.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 80,80,220,180 red id d1_atomic_box", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        nextFrameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 120,120,300,220 blue id d2_atomic_box", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Observe synchronous `$activeCapturedDisplayID` publication during Display 2 -> Display 1 switch.
        struct ObservedSnapshot {
            let publishedDisplayID: CGDirectDisplayID
            let overlayDisplayID: CGDirectDisplayID
            let inkDisplayID: CGDirectDisplayID
            let screenBounds: CGRect
            let projectedShapeIDs: [String]
        }
        var snapshots: [ObservedSnapshot] = []
        let cancellable = state.$activeCapturedDisplayID
            .dropFirst()
            .sink { newDisplayID in
                snapshots.append(
                    ObservedSnapshot(
                        publishedDisplayID: newDisplayID,
                        overlayDisplayID: session.drawingOverlay.activeDisplayID,
                        inkDisplayID: session.inkLayer.activeDisplayID,
                        screenBounds: session.commandExecutor.coordinateSpace.screenBounds,
                        projectedShapeIDs: state.shapes(forDisplay: newDisplayID).compactMap(\.shapeID)
                    )
                )
            }
        defer { cancellable.cancel() }

        nextFrameBox.value = frame1
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let snap = try XCTUnwrap(snapshots.last)
        XCTAssertEqual(snap.publishedDisplayID, display1ID)
        XCTAssertEqual(snap.overlayDisplayID, display1ID, "drawingOverlay must switch display BEFORE activeCapturedDisplayID publishes")
        XCTAssertEqual(snap.inkDisplayID, display1ID, "inkLayer must switch display BEFORE activeCapturedDisplayID publishes")
        XCTAssertEqual(snap.screenBounds, display1Bounds, "coordinateSpace must update BEFORE activeCapturedDisplayID publishes")
        XCTAssertEqual(
            snap.projectedShapeIDs,
            ["d1_atomic_box"],
            "AppState shapes must already match Display 1 when activeCapturedDisplayID publishes (never stale Display 2 shapes)"
        )

        // Also verify nil rawFrame clears any stale multi-display layout cleanly.
        let displays = [
            DisplayDescriptor(displayID: display1ID, bounds: display1Bounds, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: display2ID, bounds: display2Bounds, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]
        session.onlineDisplaysProvider = { displays }
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        XCTAssertNotNil(session.lastMultiDisplayLayout)

        nextFrameBox.value = nil
        let nilResult = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        XCTAssertNil(nilResult)
        XCTAssertNil(session.lastMultiDisplayLayout, "captureLatestFrame returning nil must clear stale lastMultiDisplayLayout")
    }

    @MainActor
    func testContract5DesktopSessionUsesRealtimeTransportWithoutConcreteResponsesDowncasts() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame(displayID: 101, screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let mock = ContractMockRealtimeTransport()
        let session = DesktopSession(
            state: state,
            realtime: mock,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )

        session.submitTextPrompt("Check protocol dispatch")
        let dispatched = await waitUntil {
            let geo = await mock.syncGeometryCount
            let texts = await mock.sentTexts.count
            return geo == 1 && texts == 1
        }
        XCTAssertTrue(dispatched, "DesktopSession must dispatch syncPictureGeometry via RealtimeTransport")

        await session.resetForNextEvalCase()
        let resetCount = await mock.resetCount
        XCTAssertEqual(resetCount, 1, "DesktopSession must dispatch resetConversation via RealtimeTransport")

        // Static guard across every file in Sources/CopilotSkydive/Skydive/.
        let skydiveDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .appendingPathComponent("Sources/CopilotSkydive/Skydive", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: skydiveDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)

        for fileURL in files {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(
                source.contains("as? Responses") || source.contains("as! Responses"),
                "\(fileURL.lastPathComponent) must not contain concrete Responses* downcasts"
            )
        }
    }

    @MainActor
    func testContract5AppStateDemotedNonUIPropertiesAndAudioMeterEmitZeroAppStateObjectWillChange() throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        var appStateBroadcasts = 0
        let stateCancellable = state.objectWillChange.sink { _ in
            appStateBroadcasts += 1
        }
        defer { stateCancellable.cancel() }

        var meterBroadcasts = 0
        let meterCancellable = state.audioMeter.objectWillChange.sink { _ in
            meterBroadcasts += 1
        }
        defer { meterCancellable.cancel() }

        // Mutate every demoted non-UI property + high-frequency audio meter accessors.
        state.statusText = "Working..."
        state.backendLabel = "Responses Direct"
        state.liveTranscript = "partial transcript"
        state.composerScreenRectCG = CGRect(x: 100, y: 24, width: 460, height: 84)
        state.inkBackgroundOn = true
        state.inkBackgroundColor = .defaultCyan
        state.inkBackgroundCanvasID = "board_1"

        // Realistic hardware mic floor (0.002 < 0.005 deadband) must stay silent on BOTH AppState and AudioMeterModel.
        state.audioRMS = 0.002
        state.audioPeak = 0.004
        XCTAssertEqual(appStateBroadcasts, 0, "Demoted AppState properties must emit zero objectWillChange events")
        XCTAssertEqual(meterBroadcasts, 0, "Mic floor 0.002 must stay below AudioMeterModel deadband")

        // Active speech level publishes ONLY on leaf AudioMeterModel — still zero top-level AppState broadcasts.
        state.audioRMS = 0.08
        state.audioPeak = 0.15
        XCTAssertEqual(appStateBroadcasts, 0, "High-frequency audio meter updates must never invalidate top-level AppState")
        XCTAssertEqual(meterBroadcasts, 1, "Leaf AudioMeterModel should publish once for active RMS update")
    }

    func testContract5VirtualInputEnforcesPrivateEventSourceAndUnconditionalFlags() throws {
        let sourcesRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .appendingPathComponent("Sources/CopilotSkydive", isDirectory: true)

        let virtualInputURL = sourcesRoot.appendingPathComponent("Skydive/VirtualInput.swift")
        let virtualInputSource = try String(contentsOf: virtualInputURL, encoding: .utf8)

        XCTAssertTrue(
            virtualInputSource.contains("makePrivateEventSource()")
                && virtualInputSource.contains("CGEventSource(stateID: .privateState)"),
            "VirtualInput.swift must route all synthetic CGEvents through a .privateState event source helper"
        )

        let forbiddenVirtualInputPatterns = [
            "mouseEventSource: nil",
            "scrollWheelEvent2Source: nil",
            "keyboardEventSource: nil",
            "if !flags.isEmpty",
            "mouseEventSource: makePrivateEventSource()",
            "scrollWheelEvent2Source: makePrivateEventSource()",
            "keyboardEventSource: makePrivateEventSource()",
        ]
        for forbidden in forbiddenVirtualInputPatterns {
            XCTAssertFalse(
                virtualInputSource.contains(forbidden),
                "VirtualInput.swift must never contain '\(forbidden)' (Issue #176: synthetic events must unwrap a non-nil .privateState source and unconditionally assign ev.flags)"
            )
        }

        // Fail-closed runtime invariant: all 6 synthetic CGEvent factories MUST return nil if
        // private event-source creation fails, never silently falling back to source: nil.
        let pt = CGPoint(x: 100, y: 100)
        XCTAssertNil(VirtualInput.makeMoveEvent(to: pt, eventSourceProvider: { nil }))
        XCTAssertNil(VirtualInput.makeDragEvent(to: pt, button: .left, eventSourceProvider: { nil }))
        XCTAssertNil(VirtualInput.makeMouseButtonEvent(.left, down: true, at: pt, eventSourceProvider: { nil }))
        XCTAssertNil(VirtualInput.makeScrollEvent(dy: -120, dx: 0, eventSourceProvider: { nil }))
        XCTAssertNil(VirtualInput.makeKeyEvent(keyCode: 0, down: true, eventSourceProvider: { nil }))
        XCTAssertNil(VirtualInput.makeUnicodeChunkEvents(Array("a".utf16), eventSourceProvider: { nil }))

        // Whitespace-tolerant scan across every production Swift file so no synthetic CGEvent
        // can reintroduce a nil event source anywhere under Sources/CopilotSkydive.
        let nilEventSourceRegex = try NSRegularExpression(
            pattern: #"(?:mouseEventSource|scrollWheelEvent2Source|keyboardEventSource)\s*:\s*nil\b"#
        )
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)
        )
        var scannedSwiftFiles = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            scannedSwiftFiles += 1
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let range = NSRange(content.startIndex..<content.endIndex, in: content)
            XCTAssertNil(
                nilEventSourceRegex.firstMatch(in: content, options: [], range: range),
                "\(fileURL.lastPathComponent) must never construct synthetic CGEvents with a nil EventSource"
            )
        }
        XCTAssertGreaterThan(scannedSwiftFiles, 0)
    }

    // MARK: - Contract 14: v2.1 Minimalist 3-Class LocalDecisionSidecar & Zero Voice-Side Braking

    func testContract14MinimalistThreeClassLocalDecisionSidecarAndZeroVoiceSideBraking() throws {
        // 1. Zero-mapping 3-class enum contract (`wait / chat / run`).
        XCTAssertEqual(VoiceRouteDecision.allCases, [.wait, .chat, .run])
        XCTAssertEqual(VoiceRouteDecision.allCases.map(\.rawValue), ["wait", "chat", "run"])
        for decision in VoiceRouteDecision.allCases {
            XCTAssertEqual(decision.rawValue, decision.semanticTokenLabel)
        }

        // 2. Exact 11 alternating native user/assistant few-shot pairs + system + final user = 24 messages.
        XCTAssertEqual(LocalDecisionSidecar.routerFewShotExamples.count, 11)
        let messages = LocalDecisionSidecar.buildRouterTemplateMessages()
        XCTAssertEqual(messages.count, 24)
        XCTAssertEqual(messages.first?["role"], "system")
        XCTAssertEqual(messages.last?["role"], "user")

        // 3. Structural source scan: model-agnostic `LocalDecisionSidecar.swift` exists,
        //    `LlamaGemmaDecisionSidecar` is gone from Sources, and `DesktopSession.swift` has zero
        //    voice-side 0ms braking/blacklisting calls (`brakeVoice`, `pendingPartialBrakes`,
        //    `VoiceBrakeClassifier`, `shouldBrakePartial`, `enqueueSteering`).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesRoot = repoRoot.appendingPathComponent("Sources/CopilotSkydive")
        let localSidecarPath = sourcesRoot.appendingPathComponent("Voice/LocalDecisionSidecar.swift")
        let legacyGemmaPath = sourcesRoot.appendingPathComponent("Voice/LlamaGemmaDecisionSidecar.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: localSidecarPath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyGemmaPath.path))

        let desktopSessionSource = try String(
            contentsOf: sourcesRoot.appendingPathComponent("Skydive/DesktopSession.swift"),
            encoding: .utf8
        )
        for forbidden in [
            "LlamaGemmaDecisionSidecar",
            "pendingPartialBrakes",
            "func brakeVoice(",
            "brakeVoice(",
            "VoiceBrakeClassifier",
            "shouldBrakePartial(",
            "func enqueueSteering(",
            "enqueueSteering(",
        ] {
            XCTAssertFalse(
                desktopSessionSource.contains(forbidden),
                "DesktopSession.swift must never reintroduce voice-side braking symbol '\(forbidden)' (v2.1 #191)"
            )
        }
    }
}
