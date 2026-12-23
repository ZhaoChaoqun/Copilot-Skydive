import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Local Mock Realtime Transport for AgentSession integration tests

private actor GateTestRealtimeTransport: RealtimeTransport {
    struct ScreenAttachmentCall: Sendable {
        let caption: String
        let byteCount: Int
    }

    struct ToolOutputCall: Sendable {
        let callID: String
        let outputJSON: String
        let hasJPEG: Bool
    }

    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var screenAttachments: [ScreenAttachmentCall] = []
    var toolOutputs: [ToolOutputCall] = []
    var userTexts: [String] = []
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func emit(_ event: RealtimeEvent) {
        eventHandler?(event)
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(text)
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        screenAttachments.append(ScreenAttachmentCall(caption: caption, byteCount: jpeg.count))
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        _value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }

    func mutate(_ block: (inout T) -> Void) {
        lock.lock()
        block(&_value)
        lock.unlock()
    }
}

private func makeTestImage(width: Int = 1600, height: Int = 1000) -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 0.12, green: 0.16, blue: 0.24, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

private func makeTestFrame(
    generation: UInt64,
    activeAppPID: pid_t? = 4201,
    activeWindowID: CGWindowID? = 9001,
    windowFrame: CGRect? = CGRect(x: 100, y: 80, width: 1200, height: 800),
    imageWidth: Int = 1600,
    imageHeight: Int = 1000
) -> CapturedFrame {
    let geom = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: 0,
        originY: 0,
        screenWidth: 1728,
        screenHeight: 1117,
        imageWidth: imageWidth,
        imageHeight: imageHeight,
        backingScaleFactor: 2.0
    )
    return CapturedFrame(
        cgImage: makeTestImage(width: 64, height: 40),
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        geometry: geom,
        thumbnail: [UInt8](repeating: 128, count: 64),
        capturedAt: CFAbsoluteTimeGetCurrent(),
        frameGeneration: generation,
        activeWindowID: activeWindowID,
        activeAppPID: activeAppPID,
        windowFrame: windowFrame
    )
}

final class ActionGateAndElectronAXTests: XCTestCase {

    // MARK: - Top 1.5: Double-Escape state machine (400ms window) & InterruptGuard

    func testDoubleEscapeDetectorAndInterruptGuard() {
        let callbackCount = LockedBox(0)
        let detector = DoubleEscapeDetector(windowSeconds: 0.40) {
            callbackCount.mutate { $0 += 1 }
        }

        // Single Escape does not trigger
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.00))
        XCTAssertFalse(detector.isTriggered)

        // Intervening non-Escape key resets window
        XCTAssertFalse(detector.recordKeyDown(keyCode: 49, timestamp: 10.10))
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.20))
        XCTAssertFalse(detector.isTriggered)

        // Press outside 400ms window (>0.40s) resets baseline instead of triggering
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.70))
        XCTAssertFalse(detector.isTriggered)

        // Press within 400ms window triggers emergency stop
        XCTAssertTrue(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 11.05))
        XCTAssertTrue(detector.isTriggered)
        XCTAssertEqual(callbackCount.value, 1)

        // InterruptGuard immediately reacts to double-Esc even when cursor did not move
        let cursor = LockedBox(CGPoint(x: 300, y: 300))
        let guardWithEsc = InterruptGuard(
            threshold: 28.0,
            escapeDetector: detector,
            cursorProvider: { cursor.value }
        )
        XCTAssertTrue(guardWithEsc.checkInterrupted())
        XCTAssertTrue(guardWithEsc.interruptReason?.contains("Esc") == true)

        // Reset Esc -> mouse jitter >28px must NOT cause false interruption (only double-Esc interrupts)
        detector.reset()
        let guardMouse = InterruptGuard(
            threshold: 28.0,
            escapeDetector: detector,
            cursorProvider: { cursor.value }
        )
        cursor.value = CGPoint(x: 310, y: 310)
        XCTAssertFalse(guardMouse.checkInterrupted())

        cursor.value = CGPoint(x: 380, y: 300)
        XCTAssertFalse(guardMouse.checkInterrupted())
        XCTAssertNil(guardMouse.interruptReason)
    }

    // MARK: - Top 1.6: Direct Unicode `text <literal>` chunking, oversized guard & PeriodSubstitutionGuard

    func testLiteralTextUnicodeChunkingOversizedGuardAndPeriodSubstitutionGuard() async throws {
        // 1. Mixed CJK + English + Emoji chunks without splitting surrogate pairs
        let mixed = "你好 Copilot Skydive 🚀✨ 测试 123"
        let chunks = DesktopText.chunkUTF16(mixed, maxUnitsPerChunk: DesktopText.unicodeChunkSize)
        XCTAssertFalse(chunks.isEmpty)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, DesktopText.unicodeChunkSize)
            if let last = chunk.last {
                XCTAssertFalse(
                    (0xD800...0xDBFF).contains(last),
                    "UTF-16 chunk must never end with a dangling high surrogate"
                )
            }
        }
        let reconstructed = String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.reduce(0) { $0 + $1.count })
        XCTAssertEqual(reconstructed, mixed)

        // 2. Oversized text (> 4096 UTF-16 units) rejected with exact error
        let oversized = String(repeating: "a", count: DesktopText.maxLiteralTextUTF16Units + 1)
        let executor = CommandExecutor(settings: DesktopInput.Settings(postEvents: false))
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: oversized))
            XCTFail("Expected oversizedTextCommand error")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .oversizedTextCommand)
            XCTAssertEqual(err.localizedDescription, "Oversized text command.")
        }

        // 3. PeriodSubstitutionGuard disables NSAutomaticPeriodSubstitutionEnabled when enabled and restores in defer
        final class PrefState: @unchecked Sendable {
            var current: Bool = true
            var writes: [Bool] = []
        }
        let prefState = PrefState()
        let mockGuard = PeriodSubstitutionGuard(
            readEnabled: { prefState.current },
            writeEnabled: { val in
                prefState.writes.append(val)
                prefState.current = val
            }
        )
        let guardedExecutor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            periodGuard: mockGuard
        )
        _ = try await guardedExecutor.execute(SkydiveAppEvent.Command(kind: .text, text: "hello  world\n第二行\t🚀"))
        XCTAssertEqual(prefState.writes, [false, true], "PeriodSubstitutionGuard must disable then restore exact original value")
        XCTAssertTrue(prefState.current, "NSAutomaticPeriodSubstitutionEnabled must be restored to true after typing")

        let observedTokens = DesktopText.tokenizeTypeText("hello  world\n第二行\t🚀")
        XCTAssertEqual(observedTokens, [.text("hello  world"), .returnKey, .text("第二行"), .tabKey, .text("🚀")])

        // When preference is already false, guard performs zero writes
        prefState.current = false
        prefState.writes.removeAll()
        _ = try await guardedExecutor.execute(SkydiveAppEvent.Command(kind: .text, text: "hi"))
        XCTAssertTrue(prefState.writes.isEmpty, "Guard must not touch preferences when already disabled")
    }

    // MARK: - Top 2.3: speechStarted onset snapshot prevents mouse/focus drift

    @MainActor
    func testSpeechStartedCapturesOnsetAppPIDAndPrewarmedFrame() async throws {
        let state = AppState()
        let transport = GateTestRealtimeTransport()
        let gate = ActionGate()
        let activeApp = LockedBox(AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201))
        let captureCalls = LockedBox<[Int]>([])

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: gate,
            captureFrameWithWidthHook: { _, width in
                captureCalls.mutate { $0.append(width) }
                let app = activeApp.value
                return makeTestFrame(generation: gate.currentGeneration, activeAppPID: app.pid, imageWidth: width)
            },
            frontmostAppProvider: { activeApp.value }
        )

        // Speech starts while user is focused on Microsoft Teams (pid 4201)
        session.dispatchEventForTesting(.speechStarted)
        try? await Task.sleep(nanoseconds: 80_000_000)

        // Verify onset snapshot immediately locked Teams PID & prewarmed frame
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetAppPID, 4201)
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetBundleID, "com.microsoft.teams2")
        XCTAssertNotNil(session.speechOnsetSnapshot?.prewarmedFrame)

        // User moves mouse / switches to Safari while still speaking
        activeApp.value = AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 5102)

        // Speech stops & final transcript arrives -> turn must keep Teams (onsetAppPID=4201) as default target context
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("看下周三的会议", isFinal: true))
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(session.turnDefaultTargetApp?.pid, 4201)
        XCTAssertEqual(session.turnDefaultTargetApp?.bundleID, "com.microsoft.teams2")

        let texts = await transport.userTexts
        XCTAssertEqual(texts.count, 1)
        let promptPayload = texts[0]
        XCTAssertTrue(promptPayload.contains("Microsoft Teams"), "Voice user payload must preserve speech-onset app")
        XCTAssertFalse(promptPayload.contains("Cmd+4"), "Voice user payload must not inject hardcoded app shortcut cheatsheets")
        XCTAssertFalse(promptPayload.contains("Safari"), "Voice user payload must not drift to post-speech app")
    }

    // MARK: - Top 3.1: No hardcoded app shortcut table, canonical 3-tier prompt & efficiency rules

    func testPromptOmitsHardcodedAppShortcutTableAndIncludesCanonicalRules() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertFalse(prompt.contains("Cmd+4"), "Must not hardcode Teams Cmd+4 in system prompt")
        XCTAssertFalse(prompt.contains("[Active App Shortcuts"), "Must not inject hardcoded shortcut table in system prompt")
        XCTAssertTrue(prompt.contains("32-command desktop protocol"))
        XCTAssertTrue(prompt.contains("Drawing sizes use picture pixels"))
        XCTAssertTrue(prompt.contains("Default save folder"))

        // Tier 2 dynamic turn header omits hardcoded app shortcut blocks
        let header = SkydiveSystemPrompt.buildTurnHeader(
            SkydiveSystemPrompt.TurnState(
                dateString: "2026-12-22",
                timeString: "17:30:00",
                monotonicSeconds: 123.45,
                frameTimestampSeconds: 123.40,
                focusedContextSummary: "Frontmost app: Microsoft Teams"
            )
        )
        XCTAssertTrue(header.contains("Frontmost app: Microsoft Teams"))
        XCTAssertFalse(header.contains("[Active App Shortcuts"))
        XCTAssertFalse(header.contains("Cmd+4"))

        // ResponsesVoiceDirectTransport system instructions use canonical SkydiveSystemPrompt without hardcoded Slack Cmd+K table
        let instructions = ResponsesVoiceDirectTransport.makeSystemInstructions(
            config: EnvConfig.shared,
            frontmostBundleID: "com.tinyspeck.slackmacgap",
            frontmostAppName: "Slack"
        )
        XCTAssertFalse(instructions.contains("[Active App Shortcuts"))
        XCTAssertFalse(instructions.contains("Cmd+K"))
        XCTAssertTrue(instructions.contains("32-command desktop protocol"))
    }

    // MARK: - Top 3.2: 1600px high-detail capture resolution

    func testHighDetail1600pxCaptureParameters() {
        XCTAssertEqual(ScreenCaptureManager.defaultMaxWidth, 1280)
        XCTAssertEqual(ScreenCaptureManager.highDetailMaxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.standard.maxWidth, 1280)
        XCTAssertEqual(CaptureQualityMode.standard.jpegQuality, 0.65, accuracy: 0.0001)
        XCTAssertEqual(CaptureQualityMode.highDetail.maxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.highDetail.jpegQuality, 0.82, accuracy: 0.0001)

        // Retina 2x 1728x1117 display -> 3456x2234 backing pixels -> downscaled to 1600px wide
        let retina1600 = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1728,
            logicalHeight: 1117,
            backingScale: 2.0,
            targetMaxWidth: ScreenCaptureManager.highDetailMaxWidth
        )
        XCTAssertEqual(retina1600.width, 1600)
        XCTAssertEqual(retina1600.height, Int((1600.0 * 1117.0 / 1728.0).rounded()))

        // 1x 1440x900 display must NOT upscale beyond native pixels
        let nonRetina = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1440,
            logicalHeight: 900,
            backingScale: 1.0,
            targetMaxWidth: 1600
        )
        XCTAssertEqual(nonRetina.width, 1440)
        XCTAssertEqual(nonRetina.height, 900)

        // Logical-point <-> image-pixel mapping round-trip on multi-display offset origin
        let geom = DisplayGeometry(
            displayID: 2,
            originX: 1728,
            originY: 0,
            screenWidth: 1920,
            screenHeight: 1080,
            imageWidth: 1600,
            imageHeight: 900,
            backingScaleFactor: 2.0
        )
        let screenPt = geom.toScreen(imgX: 800, imgY: 450)
        XCTAssertEqual(screenPt.x, 1728 + 960, accuracy: 0.5)
        XCTAssertEqual(screenPt.y, 540, accuracy: 0.5)
        let backPixel = geom.toImage(screenX: screenPt.x, screenY: screenPt.y)
        XCTAssertEqual(backPixel.x, 800, accuracy: 0.5)
        XCTAssertEqual(backPixel.y, 450, accuracy: 0.5)
        let backingPx = geom.toBackingPixels(screenX: screenPt.x, screenY: screenPt.y)
        XCTAssertEqual(backingPx.x, 1920, accuracy: 0.5)
        XCTAssertEqual(backingPx.y, 1080, accuracy: 0.5)
        let backScreen = geom.backingToScreen(pixelX: backingPx.x, pixelY: backingPx.y)
        XCTAssertEqual(backScreen.x, screenPt.x, accuracy: 0.5)
        XCTAssertEqual(backScreen.y, screenPt.y, accuracy: 0.5)
    }

    // MARK: - Consecutive spaces stay intact through UTF-16 chunking without clipboard mutation

    func testTextWithConsecutiveSpacesPreservesExactUTF16Units() {
        for sample in ["hello world", "hello  world", "  indented", String(repeating: "中文 ", count: 60)] {
            let chunks = DesktopText.chunkUTF16(sample)
            let reconstructed = String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.reduce(0) { $0 + $1.count })
            XCTAssertEqual(reconstructed, sample)
        }
    }
}
