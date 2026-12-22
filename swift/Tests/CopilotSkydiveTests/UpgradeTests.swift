import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic offline mock transport for AgentSession tests

private actor MockRealtimeTransport: RealtimeTransport {
    struct UserTextCall: Sendable {
        let text: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    struct ScreenAttachmentCall: Sendable {
        let caption: String
        let byteCount: Int
    }

    struct ToolOutputCall: Sendable {
        let callID: String
        let outputJSON: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var userTexts: [UserTextCall] = []
    var screenAttachments: [ScreenAttachmentCall] = []
    var toolOutputs: [ToolOutputCall] = []
    var createResponseCount = 0
    var cancelResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func connect() async throws {
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
    }

    func connected() async -> Bool {
        isConnected
    }

    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(UserTextCall(text: text, hasJPEG: attachedJPEG != nil, triggerResponse: triggerResponse))
        if triggerResponse {
            createResponseCount += 1
        }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        screenAttachments.append(ScreenAttachmentCall(caption: caption, byteCount: jpeg.count))
    }

    func createResponse() async throws {
        createResponseCount += 1
    }

    func cancelResponse() async {
        cancelResponseCount += 1
    }
}

private actor ConcurrencyRecorder {
    private var inFlight = 0
    var maxInFlight = 0
    var executionOrder: [String] = []

    func enter(_ id: String) {
        inFlight += 1
        if inFlight > maxInFlight {
            maxInFlight = inFlight
        }
        executionOrder.append(id)
    }

    func leave() {
        inFlight -= 1
    }
}

// MARK: - Helper image builders

private func makeSolidCGImage(width: Int, height: Int, r: CGFloat = 1.0, g: CGFloat = 1.0, b: CGFloat = 1.0) -> CGImage {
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
    ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

private func makeSyntheticFrame(width: Int = 1280, height: Int = 720) -> CapturedFrame {
    let img = makeSolidCGImage(width: width, height: height)
    let geo = DisplayGeometry(
        displayID: 1,
        originX: 0,
        originY: 0,
        screenWidth: Double(width),
        screenHeight: Double(height),
        imageWidth: width,
        imageHeight: height
    )
    return CapturedFrame(
        cgImage: img,
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        geometry: geo,
        thumbnail: [UInt8](repeating: 128, count: 32 * 20),
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

// MARK: - P0 / P1 Upgrade Verification Suite

final class UpgradeTests: XCTestCase {

    // MARK: P0-1 VirtualInput main-thread safety & DesktopText tokenization

    @MainActor
    func testVirtualInputMainSyncAndOffMainExecutionNeverDeadlock() async {
        // 1. Direct call from @MainActor MUST NOT deadlock
        let onMain = VirtualInput.runOnMainSync { Thread.isMainThread }
        XCTAssertTrue(onMain)

        // 2. Call from background input queue can bounce safely to main thread
        let bouncedFromOffMain: (Bool, Bool) = await VirtualInput.performOffMain {
            let offMain = !Thread.isMainThread
            let backOnMain = VirtualInput.runOnMainSync { Thread.isMainThread }
            return (offMain, backOnMain)
        }
        XCTAssertTrue(bouncedFromOffMain.0)
        XCTAssertTrue(bouncedFromOffMain.1)
    }

    func testDesktopTextTokenizeTypeText() {
        XCTAssertEqual(DesktopText.tokenizeTypeText(""), [])
        XCTAssertEqual(DesktopText.tokenizeTypeText("Hello 世界"), [.text("Hello 世界")])
        XCTAssertEqual(
            DesktopText.tokenizeTypeText("line1\nline2\tcol2\r\n\n"),
            [
                .text("line1"),
                .returnKey,
                .text("line2"),
                .tabKey,
                .text("col2"),
                .returnKey,
                .returnKey
            ]
        )
    }

    @MainActor
    func testPerformOffMainExecutesOffMainThread() async {
        XCTAssertTrue(Thread.isMainThread)
        let ranOnBackground = await VirtualInput.performOffMain {
            !Thread.isMainThread
        }
        XCTAssertTrue(ranOnBackground)
    }

    // MARK: P0-2 ExternalAppTracker never targets CopilotSkydive itself

    func testExternalAppTrackerIgnoresSelfAndResolvesFallback() {
        let tracker = ExternalAppTracker(ownPID: 9999, ownBundleID: "com.copilot.skydive")

        XCTAssertTrue(tracker.isSelfApp(pid: 9999, bundleID: "any.bundle", name: "Anything"))
        XCTAssertTrue(tracker.isSelfApp(pid: 123, bundleID: "com.copilot.skydive", name: "Other"))
        XCTAssertTrue(tracker.isSelfApp(pid: 124, bundleID: "other.id", name: "Copilot Skydive"))
        XCTAssertTrue(tracker.isSelfApp(pid: 125, bundleID: "other.id", name: "CopilotSkydive"))
        XCTAssertFalse(tracker.isSelfApp(pid: 500, bundleID: "com.microsoft.teams2", name: "Microsoft Teams"))

        // Recording Teams succeeds; recording self is rejected and preserves Teams
        XCTAssertTrue(tracker.recordCandidate(pid: 500, name: "Microsoft Teams", bundleID: "com.microsoft.teams2"))
        XCTAssertFalse(tracker.recordCandidate(pid: 9999, name: "Copilot Skydive", bundleID: "com.copilot.skydive"))
        XCTAssertEqual(tracker.lastExternalApp()?.name, "Microsoft Teams")

        let selfIdentity = AppIdentity(name: "Copilot Skydive", bundleID: "com.copilot.skydive", pid: 9999)
        let fallbackWindows = [
            selfIdentity,
            AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 700)
        ]

        // When frontmost is self and Teams is alive -> resolves to Teams
        let resolvedAlive = tracker.resolveTargetApp(
            currentFrontmost: selfIdentity,
            windowFallback: fallbackWindows,
            isProcessAlive: { $0 == 500 }
        )
        XCTAssertEqual(resolvedAlive.pid, 500)
        XCTAssertEqual(resolvedAlive.name, "Microsoft Teams")

        // When Teams exited -> falls back to topmost non-self window (Safari)
        let resolvedWindow = tracker.resolveTargetApp(
            currentFrontmost: selfIdentity,
            windowFallback: fallbackWindows,
            isProcessAlive: { _ in false }
        )
        XCTAssertEqual(resolvedWindow.pid, 700)
        XCTAssertEqual(resolvedWindow.name, "Safari")
    }

    // MARK: P0-3 & P0-5 Serial command queue, interrupt cancellation & screenshot closed loop

    @MainActor
    func testSerialCommandQueueExecutesSequentiallyAndTriggersSingleResponse() async throws {
        let mockRT = MockRealtimeTransport()
        let recorder = ConcurrencyRecorder()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()

        let session = DesktopSession(
            state: state,
            realtime: mockRT,
            telemetry: telemetry,
            captureFrameHook: { _ in makeSyntheticFrame() },
            testToolHook: { name, args in
                let label = (args["id"] as? String) ?? name
                await recorder.enter(label)
                try? await Task.sleep(nanoseconds: 45_000_000)
                await recorder.leave()
                return ["ok": true, "executed": label]
            }
        )

        // Server starts one response emitting 3 canonical commands in a single turn
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("box 10,10,100,100 red id t1\nbox 20,20,120,120 blue id t2\nbox 30,30,140,140 green id t3\n"))
        session.dispatchEventForTesting(.responseDone)

        // Wait until queue drains cleanly and sends one consolidated continuation
        for _ in 0..<60 {
            if !session.isCommandRunnerActive && session.pendingCommandCount == 0 {
                let texts = await mockRT.userTexts
                let creates = await mockRT.createResponseCount
                if texts.count == 1 && creates >= 1 { break }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let maxConcurrent = await recorder.maxInFlight
        let order = await recorder.executionOrder
        let texts = await mockRT.userTexts
        let createCount = await mockRT.createResponseCount

        XCTAssertEqual(maxConcurrent, 1, "Commands must NEVER execute concurrently")
        XCTAssertEqual(order, ["t1", "t2", "t3"], "Commands must run in strict FIFO order")
        XCTAssertEqual(texts.count, 1)
        XCTAssertTrue(texts[0].text.contains("t1"))
        XCTAssertTrue(texts[0].text.contains("t2"))
        XCTAssertTrue(texts[0].text.contains("t3"))
        XCTAssertEqual(createCount, 1, "Exactly one continuation must be sent after draining the command batch")
    }

    @MainActor
    func testInterruptCancelsQueuedCommandsAndSendsCancelResponse() async throws {
        let mockRT = MockRealtimeTransport()
        let recorder = ConcurrencyRecorder()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()

        let session = DesktopSession(
            state: state,
            realtime: mockRT,
            telemetry: telemetry,
            captureFrameHook: { _ in makeSyntheticFrame() },
            testToolHook: { _, args in
                let label = (args["id"] as? String) ?? "x"
                await recorder.enter(label)
                try? await Task.sleep(nanoseconds: 180_000_000)
                await recorder.leave()
                return ["ok": true]
            }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("box 10,10,100,100 red id a1\nbox 20,20,120,120 blue id a2\nbox 30,30,140,140 green id a3\n"))

        // Let a1 start, then interrupt immediately
        try await Task.sleep(nanoseconds: 35_000_000)
        session.interrupt()

        try await Task.sleep(nanoseconds: 120_000_000)

        let order = await recorder.executionOrder
        let cancelCount = await mockRT.cancelResponseCount
        let createCount = await mockRT.createResponseCount
        let texts = await mockRT.userTexts

        XCTAssertEqual(session.pendingCommandCount, 0)
        XCTAssertFalse(session.isCommandRunnerActive)
        XCTAssertEqual(order, ["a1"], "Queued commands a2 and a3 must not start after interrupt()")
        XCTAssertEqual(texts.count, 0, "Cancelled command output must not be posted after interrupt()")
        XCTAssertGreaterThanOrEqual(cancelCount, 1)
        XCTAssertEqual(createCount, 0)
    }

    @MainActor
    func testVoiceFirstTurnAttachesScreenshotOnFinalTranscript() async throws {
        let mockRT = MockRealtimeTransport()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: mockRT,
            telemetry: telemetry,
            captureFrameHook: { _ in makeSyntheticFrame() }
        )

        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("帮我看下当前屏幕", isFinal: true))

        for _ in 0..<40 {
            if await mockRT.createResponseCount >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let texts = await mockRT.userTexts
        let creates = await mockRT.createResponseCount
        XCTAssertEqual(texts.count, 1, "Final voice transcript must send enriched prompt with fresh screenshot")
        XCTAssertTrue(texts[0].hasJPEG)
        XCTAssertTrue(texts[0].text.contains("Monotonic time:"))
        XCTAssertEqual(creates, 1)
    }

    @MainActor
    func testSubmitTextReleasesFocusAndAttachesScreenshot() async throws {
        let mockRT = MockRealtimeTransport()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()
        var releasedFocus = false
        state.onReleaseFocus = { releasedFocus = true }

        let session = DesktopSession(
            state: state,
            realtime: mockRT,
            telemetry: telemetry,
            captureFrameHook: { _ in makeSyntheticFrame() }
        )

        session.submitTextPrompt("Switch Teams calendar to Friday")
        XCTAssertTrue(releasedFocus, "submitTextPrompt must immediately release Composer focus")

        for _ in 0..<40 {
            if await mockRT.userTexts.count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let texts = await mockRT.userTexts
        XCTAssertEqual(texts.count, 1)
        XCTAssertTrue(texts[0].hasJPEG)
        XCTAssertTrue(texts[0].triggerResponse)
        XCTAssertTrue(texts[0].text.contains("Monotonic time:"))
    }

    // MARK: P0-6 Canonical 3-tier prompt & reply parser defaults

    func testCanonicalSystemPromptAndReplyParserDefaults() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertTrue(prompt.contains("33-command desktop protocol"))
        XCTAssertTrue(prompt.contains("Use release before text when any keys or modifiers are held."))

        // Pure-vision reply move + decoupled click supports pixel and normalized coordinates
        var parser = DesktopCommandSyntax.ReplyStreamParser()
        let events = parser.feed("move 100,200\nclick\nmove 0.5 0.25\nclick right\n") + parser.finish()
        let cmds = events.compactMap { evt -> SkydiveAppEvent.Command? in
            if case .command(let cmd) = evt { return cmd }
            return nil
        }
        XCTAssertEqual(cmds.count, 4)
        XCTAssertEqual(cmds.map(\.kind), [.move, .click, .move, .click])
    }

    // MARK: P1-1 TelemetryLogger JSONL persistence

    func testTelemetryLoggerWritesJSONLAndHonorsPrivacyControls() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-telemetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        guard let url = logger.fileURL else {
            return XCTFail("Expected telemetry fileURL")
        }
        XCTAssertTrue(url.lastPathComponent.hasPrefix("events-"))
        XCTAssertTrue(url.lastPathComponent.hasSuffix(".jsonl"))

        logger.logSessionStart(backend: "terra-direct", model: "gpt-6.1-terra", voiceHotkey: "⌃⌥Space")
        logger.newTurn(source: "text", prompt: "Click 23", frontmostApp: "Microsoft Teams")
        XCTAssertEqual(logger.currentTurn, 1)
        logger.logUserInput(source: "text", text: "Click 23", isFinal: true)
        logger.logToolCall(step: 1, tool: "click", ok: true, durationMs: 520.6, frontmostApp: "Microsoft Teams", screenChanged: true)
        logger.logAssistantReply("Switched to April 23.")
        logger.logError("sample err", context: "unitTest")
        logger.flush()

        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 6)

        let records: [[String: Any]] = try lines.map { line in
            let data = Data(line.utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(records.map { $0["name"] as? String }, [
            "session.start", "turn.start", "user.input", "tool.call", "assistant.reply", "error"
        ])
        XCTAssertEqual(records[3]["screen_changed"] as? Bool, true)
        XCTAssertEqual(records[3]["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(records[4]["text"] as? String, "Switched to April 23.")

        // Disabled logger writes nothing
        let disabled = TelemetryLogger(directory: tmpDir, enabledOverride: false, keepTextOverride: true)
        XCTAssertNil(disabled.fileURL)

        // Redacted text logger masks free-text fields while retaining structured metadata
        let redactedURL = tmpDir.appendingPathComponent("redacted.jsonl")
        let redacted = TelemetryLogger(enabledOverride: true, keepTextOverride: false, eventsFileURL: redactedURL)
        redacted.logUserInput(source: "text", text: "secret text")
        redacted.logAssistantReply("secret reply")
        redacted.flush()
        let redactedLines = try String(contentsOf: redactedURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(redactedLines.count, 2)
        let r0 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(redactedLines[0].utf8)) as? [String: Any])
        let r1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(redactedLines[1].utf8)) as? [String: Any])
        XCTAssertEqual(r0["text"] as? String, "<redacted:11>")
        XCTAssertEqual(r1["text"] as? String, "<redacted:12>")
    }
}
