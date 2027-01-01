import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor ReliabilityMockTransport: RealtimeTransport {
    struct SentTurn: Sendable {
        let text: String
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConnected = true
    private(set) var sentTurns: [SentTurn] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        sentTurns.append(SentTurn(text: text, attachedImages: images, triggerResponse: triggerResponse))
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTurns.append(SentTurn(text: text, attachedImages: attachedImages, triggerResponse: triggerResponse))
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

private final class ReliabilityLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.withLock { transform(&storage) }
    }
}

final class Issue27And29ReliabilityTests: XCTestCase {

    // MARK: - Helpers

    private func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.8) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(
            dest,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// Creates a `1280×720` primary frame reproducing Issue #27 (`7fd4d7c3`):
    /// top `90%` (`y = 0..<648` in top-left coords, covering `ny = 0.82 -> y = 590`) is pure black `#000000`,
    /// while bottom `10%` (`y = 648..<720` in top-left coords) is pure white `#FFFFFF` (wallpaper/Dock edge).
    /// When composed into a `1280×840` multi-display frame (appending a `120px` thumbnail strip at the bottom),
    /// sampling `ny = 0.82` on the composite shifts downward to `y = 688..722` (the bright bottom strip!).
    private func makeIssue27PrimaryFrame(
        displayID: CGDirectDisplayID = 101,
        width: Int = 1280,
        height: Int = 720,
        capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        // CoreGraphics origin is bottom-left: y=0..<72 is the bottom 10% (top-left y=648..<720).
        let bottomStripHeight = height / 10
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: bottomStripHeight))
        ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: bottomStripHeight, width: width, height: height - bottomStripHeight))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        let jpeg = try encodeJPEG(cgImage)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 1512,
            screenHeight: 982,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: [UInt8](repeating: 16, count: 640),
            capturedAt: capturedAt
        )
    }

    private func makeSolidFrame(
        tagByte: UInt8,
        capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        width: Int = 640,
        height: Int = 360
    ) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let pixels = [UInt8](repeating: tagByte, count: width * height * 4)
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        var jpeg = try encodeJPEG(cgImage)
        // Append distinct JPEG comment-like marker tail isn't needed; solid luma tagByte already makes JPEGs distinct,
        // and appending a tiny deterministic sentinel guarantees strict inequality even across encoder compression.
        jpeg.append(contentsOf: [tagByte])
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: width,
            imageHeight: height
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: [UInt8](repeating: tagByte, count: 640),
            capturedAt: capturedAt
        )
    }

    private func waitUntil(
        timeoutSeconds: Double = 3.0,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - Issue #27: Multi-display `prewarmedFrame` preserves uncomposed primary backdrop

    @MainActor
    func testMultiDisplayPrewarmedVoiceTurnPreservesUncomposedPrimaryBackdropForNarrationAndInkText() async throws {
        let suiteName = "skydive.test.issue27.backdrop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let primaryID: CGDirectDisplayID = 101
        let secondaryID: CGDirectDisplayID = 202
        let displays = [
            DisplayDescriptor(
                displayID: primaryID,
                bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                backingScaleFactor: 2.0,
                isMain: true,
                name: "Built-in"
            ),
            DisplayDescriptor(
                displayID: secondaryID,
                bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
                backingScaleFactor: 2.0,
                isMain: false,
                name: "External"
            ),
        ]

        let primaryFrame = try makeIssue27PrimaryFrame(displayID: primaryID)
        let captureCount = ReliabilityLockedBox(0)
        let transport = ReliabilityMockTransport()
        let state = AppState(userDefaults: defaults)
        state.singleDisplayMode = false

        let env = DesktopEnvironment(
            captureFrame: { _ in
                captureCount.mutate { $0 += 1 }
                return primaryFrame
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 777) },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.onlineDisplaysProvider = { displays }
        session.physicalCursorDisplayProvider = { primaryID }

        // 1. Speech onset prewarms the multi-display composite frame (1280×840) while preserving uncomposed 1280×720 backdrop.
        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted)
        let prewarmedReady = await waitUntil { session.prewarmedFrame != nil }
        XCTAssertTrue(prewarmedReady)

        let prewarmed = try XCTUnwrap(session.prewarmedFrame)
        XCTAssertEqual(prewarmed.cgImage.width, 1280)
        XCTAssertGreaterThan(prewarmed.cgImage.height, 720, "Multi-display composite must append the bottom thumbnail strip")
        let uncomposedBackdrop = try XCTUnwrap(
            prewarmed.backdropCGImage,
            "Multi-display composite prewarmedFrame must retain uncomposed primary CGImage"
        )
        XCTAssertEqual(uncomposedBackdrop.width, 1280)
        XCTAssertEqual(uncomposedBackdrop.height, 720)

        // Confirm the test fixture reproduces the exact Issue #27 geometry shift:
        // Sampling ny=0.82 on the 1280×840 composite hits the bright bottom strip (false light backdrop),
        // whereas sampling ny=0.82 on the uncomposed 1280×720 primary image sees the pure black window.
        XCTAssertFalse(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: prewarmed.cgImage),
            "Sampling the composed 1280×840 image at ny=0.82 must reproduce the bright-strip false classification"
        )
        XCTAssertTrue(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: uncomposedBackdrop),
            "Sampling the uncomposed 1280×720 primary image at ny=0.82 must classify the dark window correctly"
        )
        XCTAssertEqual(captureCount.value, 1)

        // 2. Final voice transcript reuses `prewarmedFrame` without triggering a duplicate capture.
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开2048", isFinal: true))
        let sentFirst = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sentFirst)
        XCTAssertEqual(captureCount.value, 1, "Voice turn must reuse prewarmedFrame")

        // 3. Stream both prose narration and desktop `ink text1` over the dark primary display region (y=590 -> ny=0.82).
        let responseWire = """
        我先打开 2048，等你指挥
        ink text1 white 24 580,590:准备好了
        stop
        """
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(responseWire + "\n"))
        session.dispatchEventForTesting(.responseDone)

        let rendered = await waitUntil {
            !session.isCommandRunnerActive
                && state.streamingAnswer == "我先打开 2048，等你指挥"
                && state.floatingLabels.contains(where: { $0.text == "准备好了" })
        }
        XCTAssertTrue(rendered)

        XCTAssertTrue(
            state.narrationUsesLightPill,
            "Narration capsule over dark window on multi-display prewarmed voice turn must flip to white pill (light pill)"
        )
        let inkLabel = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "准备好了" }))
        XCTAssertEqual(inkLabel.color, "black", "Desktop ink text1 over dark primary backdrop must resolve black text")
        XCTAssertEqual(inkLabel.backgroundColor, "white", "Desktop ink text1 over dark primary backdrop must resolve white pill")
    }

    func testCapturedFrameWithContextPreservesBackdropCGImage() throws {
        let primary = try makeIssue27PrimaryFrame()
        let composite = try makeSolidFrame(tagByte: 200, width: 1280, height: 840)
        let frame = CapturedFrame(
            cgImage: composite.cgImage,
            jpegData: composite.jpegData,
            geometry: primary.geometry,
            thumbnail: primary.thumbnail,
            capturedAt: primary.capturedAt,
            backdropCGImage: primary.cgImage
        )

        let updated = frame.withContext(frameGeneration: 42, activeAppPID: 999)
        XCTAssertEqual(updated.frameGeneration, 42)
        XCTAssertEqual(updated.activeAppPID, 999)
        XCTAssertEqual(updated.backdropCGImage?.width, primary.cgImage.width)
        XCTAssertEqual(updated.backdropCGImage?.height, primary.cgImage.height)
    }

    // MARK: - Issue #29: Stale `prewarmedFrame` invalidation & Interrupted-Action Tier-2 Summary

    @MainActor
    func testSteeringAfterExternalActionInvalidatesPrewarmedFrameAndSurfacesTier2SummaryOnce() async throws {
        let preActionFrame = try makeSolidFrame(tagByte: 30, capturedAt: CFAbsoluteTimeGetCurrent() - 1.0)
        let postActionFrame = try makeSolidFrame(tagByte: 210, capturedAt: CFAbsoluteTimeGetCurrent())
        let captureIndex = ReliabilityLockedBox(0)
        let sleepEntered = ReliabilityLockedBox(false)
        let transport = ReliabilityMockTransport()
        let state = AppState()

        let env = DesktopEnvironment(
            captureFrame: { _ in
                var idx = 0
                captureIndex.mutate {
                    $0 += 1
                    idx = $0
                }
                // Capture 1 (Turn 1 input) returns preActionFrame;
                // Capture 2 (fresh post-interrupt Turn 2 capture) returns postActionFrame.
                return idx <= 1 ? preActionFrame : postActionFrame
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { ns in
                if ns >= 200_000_000 {
                    sleepEntered.value = true
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )

        final class SpotlightSteerRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 1.0)
            }
        }
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            voiceRouter: SpotlightSteerRouter()
        )

        // Turn 1 starts and executes `hotkey spotlight`, then sits inside `sleep 250`.
        session.submitTextPrompt("打开2048")
        let turn1Sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(turn1Sent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\nsleep 250\n"))
        let hotkeyRanAndSleeping = await waitUntil {
            sleepEntered.value && session.lastExternalActionAt > 0
        }
        XCTAssertTrue(hotkeyRanAndSleeping)

        // While Turn 1 is still active, speechStarted must NOT waste a prewarm screenshot capture.
        session.dispatchEventForTesting(.speechStarted)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertNil(session.prewarmedFrame, "speechStarted during an active turn must not prewarm a stale frame")
        XCTAssertEqual(captureIndex.value, 1)

        // In v2.1, mid-turn voice `.run` NEVER cancels in-flight commands or bumps turnEpoch:
        // it updates ActiveGoal and drains cleanly with a fresh post-action screenshot + EffectLedger
        // right when Round 1 finishes!
        let epoch = session.turnEpoch
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("I say command and you act.", isFinal: true))
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.turnEpoch, epoch, "v2.1 voice .run must NEVER bump turnEpoch or cancel active commands")
        session.dispatchEventForTesting(.responseDone)
        let turn2Sent = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(turn2Sent)

        XCTAssertEqual(
            captureIndex.value,
            2,
            "Continuation after hotkey spotlight must capture a fresh post-action frame"
        )
        let turn2 = await transport.sentTurns[1]
        XCTAssertEqual(
            turn2.attachedImages.first?.jpegData,
            postActionFrame.jpegData,
            "Turn 2 must send the freshly captured post-action screenshot, not the stale prewarmedFrame"
        )
        XCTAssertTrue(
            turn2.text.contains("[EffectLedger]") && turn2.text.contains("hotkey spotlight"),
            "The continuation must report the executed OS action"
        )
        XCTAssertEqual(session.turnEpoch, epoch, "v2.1 single-track drain stays on same turnEpoch")
        XCTAssertNil(session.lastInterruptedActionSummary, "Drain continuation must not create a hard-interrupt notice")

        // Turn 3 must NOT repeat the consumed interrupted-action note.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let turn2Finished = await waitUntil { !session.isCommandRunnerActive && state.phase == .idle }
        XCTAssertTrue(turn2Finished)

        session.submitTextPrompt("继续")
        let turn3Sent = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(turn3Sent)
        let turn3 = await transport.sentTurns[2]
        XCTAssertFalse(
            turn3.text.contains("Prior actions:") || turn3.text.contains("Interrupted prior turn executed:") || turn3.text.contains("[EffectLedger]"),
            "Interrupted action summary must only appear once on the immediately following turn"
        )
    }

    @MainActor
    func testRunUserTurnDiscardsBackdatedPrewarmedFramePredatingLastExternalActionAt() async throws {
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let captureCallCount = ReliabilityLockedBox(0)
        let freshFrame = try makeSolidFrame(tagByte: 245, capturedAt: CFAbsoluteTimeGetCurrent() + 10.0)
        let backdatedTimestamp = CFAbsoluteTimeGetCurrent() - 120.0
        let staleFrame = try makeSolidFrame(tagByte: 20, capturedAt: backdatedTimestamp)

        let env = DesktopEnvironment(
            captureFrame: { _ in
                var call = 0
                captureCallCount.mutate {
                    $0 += 1
                    call = $0
                }
                return call == 1 ? staleFrame : freshFrame
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        // Execute an external OS action so `lastExternalActionAt` is set to ~now.
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, rawLine: "hotkey spotlight", hotkeyName: "spotlight")
        )
        XCTAssertGreaterThan(session.lastExternalActionAt, backdatedTimestamp)

        // Simulate speechStarted receiving a prewarmed frame captured strictly before `lastExternalActionAt`.
        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted)
        let prewarmReady = await waitUntil { session.prewarmedFrame != nil }
        XCTAssertTrue(prewarmReady)
        XCTAssertEqual(captureCallCount.value, 1)

        // Voice turn arrives without interrupting an active turn; `runUserTurn` must still reject the backdated frame.
        session.dispatchEventForTesting(.userTranscript("Check Spotlight", isFinal: true))
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent)

        XCTAssertEqual(captureCallCount.value, 2, "Stale prewarmedFrame (capturedAt < lastExternalActionAt) must force fresh capture")
        let turn = await transport.sentTurns[0]
        XCTAssertEqual(turn.attachedImages.first?.jpegData, freshFrame.jpegData)
    }

    @MainActor
    func testExplicitInterruptClearsPrewarmedFrameAndCancelsInFlightSpeechOnsetTaskAfterExternalAction() async throws {
        let frame = try makeSolidFrame(tagByte: 90)
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let sleepEntered = ReliabilityLockedBox(false)
        let captureCalls = ReliabilityLockedBox(0)

        let env = DesktopEnvironment(
            captureFrame: { _ in
                var call = 0
                captureCalls.mutate {
                    $0 += 1
                    call = $0
                }
                if call == 2 {
                    // Slow speechOnset prewarm capture so we verify interrupt() cancels it before it writes prewarmedFrame.
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                return frame
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { ns in
                if ns >= 200_000_000 {
                    sleepEntered.value = true
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("打开应用")
        let sent1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent1)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\nsleep 250\n"))
        let activeAfterHotkey = await waitUntil { sleepEntered.value }
        XCTAssertTrue(activeAfterHotkey)

        // speechStarted while Turn 1 is active must not spawn a wasted prewarm capture task.
        session.dispatchEventForTesting(.speechStarted)
        XCTAssertNil(session.speechOnsetTask)

        session.interrupt()

        XCTAssertNil(session.prewarmedFrame, "interrupt() must clear prewarmedFrame after external action")
        XCTAssertNil(session.speechOnsetTask, "interrupt() must leave speechOnsetTask cleared after external action")
        XCTAssertNil(session.speechOnsetSnapshot?.prewarmedFrame, "interrupt() must clear speechOnsetSnapshot's prewarmed frame")
        XCTAssertEqual(session.lastInterruptedActionSummary, "confirmed: hotkey spotlight")

        // Ensure no background capture repopulates prewarmedFrame after interrupt().
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(session.prewarmedFrame, "prewarmedFrame must remain nil after interrupt()")
    }

    @MainActor
    func testInFlightSpeechOnsetCaptureStartedBeforeExternalActionDoesNotWritePrewarmedFrame() async throws {
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let captureCalls = ReliabilityLockedBox(0)
        let firstCaptureEntered = ReliabilityLockedBox(false)
        let firstCaptureReturned = ReliabilityLockedBox(false)
        let freshPostActionFrame = try makeSolidFrame(tagByte: 235)

        let env = DesktopEnvironment(
            captureFrame: { [self] _ in
                var call = 0
                captureCalls.mutate {
                    $0 += 1
                    call = $0
                }
                if call == 1 {
                    firstCaptureEntered.value = true
                    // Simulate non-cancellable screenshot + JPEG encode that finishes AFTER the OS action
                    // and stamps `capturedAt` at completion time (post-action), even though pixels were pre-action.
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                            continuation.resume()
                        }
                    }
                    firstCaptureReturned.value = true
                    return try? self.makeSolidFrame(tagByte: 25, capturedAt: CFAbsoluteTimeGetCurrent())
                }
                return freshPostActionFrame
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        // 1. Speech onset begins capturing BEFORE the external OS action.
        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted)
        let entered = await waitUntil { firstCaptureEntered.value }
        XCTAssertTrue(entered)

        // 2. External OS action executes while capture #1 is still encoding.
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, rawLine: "hotkey spotlight", hotkeyName: "spotlight")
        )
        XCTAssertGreaterThan(session.lastExternalActionAt, 0)

        // 3. Wait for capture #1 to finish returning its post-stamped frame; it MUST be discarded.
        let returned = await waitUntil { firstCaptureReturned.value }
        XCTAssertTrue(returned)
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertNil(
            session.prewarmedFrame,
            "In-flight speechOnsetTask started before external OS action must not write prewarmedFrame even if capturedAt > lastExternalActionAt"
        )
        XCTAssertNil(
            session.speechOnsetSnapshot?.prewarmedFrame,
            "speechOnsetSnapshot must not receive a pre-action frame that finished encoding after an external OS action"
        )

        // 4. Final transcript must force a fresh capture (#2) instead of reusing the raced pre-action capture.
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true))
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(captureCalls.value, 2)
        let turn = await transport.sentTurns[0]
        XCTAssertEqual(turn.attachedImages.first?.jpegData, freshPostActionFrame.jpegData)
    }

    @MainActor
    func testPartialTranscriptPrewarmStartedBeforeExternalActionDoesNotWritePrewarmedFrame() async throws {
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let firstCaptureEntered = ReliabilityLockedBox(false)
        let firstCaptureReturned = ReliabilityLockedBox(false)

        let env = DesktopEnvironment(
            captureFrame: { [self] _ in
                firstCaptureEntered.value = true
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                        continuation.resume()
                    }
                }
                firstCaptureReturned.value = true
                return try? self.makeSolidFrame(tagByte: 40, capturedAt: CFAbsoluteTimeGetCurrent())
            },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.dispatchEventForTesting(.userTranscript("打开", isFinal: false))
        let entered = await waitUntil { firstCaptureEntered.value }
        XCTAssertTrue(entered)

        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, rawLine: "hotkey spotlight", hotkeyName: "spotlight")
        )

        let returned = await waitUntil { firstCaptureReturned.value }
        XCTAssertTrue(returned)
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertNil(
            session.prewarmedFrame,
            "Partial-transcript prewarm started before external OS action must not write prewarmedFrame"
        )
    }

    @MainActor
    func testInterruptingOverlayOnlyTurnDoesNotEmitInterruptedExternalActionNote() async throws {
        let frame = try makeSolidFrame(tagByte: 120, capturedAt: CFAbsoluteTimeGetCurrent() + 5.0)
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let captureCalls = ReliabilityLockedBox(0)

        let env = DesktopEnvironment(
            captureFrame: { _ in
                captureCalls.mutate { $0 += 1 }
                return frame
            },
            frontmostApp: { ("Notes", "com.apple.Notes", 202) },
            postActionSleep: { _ in }
        )

        final class OverlayRedirectRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 1.0)
            }
        }
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            voiceRouter: OverlayRedirectRouter()
        )

        session.submitTextPrompt("圈一下按钮")
        let sent1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent1)

        // Execute only an overlay annotation (no external OS action) and keep turn open.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("box 100,100,300,200 red id hint\n"))
        let boxDrawn = await waitUntil { !session.drawingOverlay.allDrawings(for: .desktop).isEmpty }
        XCTAssertTrue(boxDrawn)
        XCTAssertEqual(session.lastExternalActionAt, 0)

        // speechStarted during an active overlay-only turn skips premature prewarm; draining captures fresh once without external-action note.
        let capturesBeforeTurn2 = captureCalls.value
        session.dispatchEventForTesting(.speechStarted)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertNil(session.prewarmedFrame)
        XCTAssertEqual(captureCalls.value, capturesBeforeTurn2)

        session.dispatchEventForTesting(.userTranscript("换成蓝色", isFinal: true))
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.responseDone)
        let sent2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sent2)

        XCTAssertEqual(captureCalls.value, capturesBeforeTurn2 + 1, "Drain Turn 2 must capture fresh once")
        let turn2 = await transport.sentTurns[1]
        XCTAssertFalse(
            turn2.text.contains("Prior actions:") || turn2.text.contains("Interrupted prior turn executed:"),
            "Overlay-only continuation must not inject external-action Tier-2 note"
        )
    }

    // MARK: - Issue #29: Spotlight Deterministic Focus Verification

    @MainActor
    func testSpotlightFocusVerificationProceedsImmediatelyWhenSpotlightAppears() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let pollCount = ReliabilityLockedBox(0)
        let toggled = ReliabilityLockedBox(false)
        let typedTexts = ReliabilityLockedBox<[String]>([])
        let pressedKeys = ReliabilityLockedBox<[String]>([])
        let pollSleepsNs = ReliabilityLockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { ns in
                pollSleepsNs.mutate { $0.append(ns) }
            },
            symbolicShortcut: { name in
                toggled.value = true
                return (true, "Triggered \(name)")
            },
            isSpotlightVisible: {
                // Preflight precedes the hotkey; a stop-time recheck follows submission.
                guard toggled.value, pressedKeys.value.isEmpty else { return false }
                var current = 0
                pollCount.mutate {
                    $0 += 1
                    current = $0
                }
                // Appear on the 3rd check (~50ms after initial check) and verify early exit.
                return current >= 3
            }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Notes\npress enter\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let done = await waitUntil {
            !session.isCommandRunnerActive && typedTexts.value == ["Notes"] && pressedKeys.value == ["enter"]
        }
        XCTAssertTrue(done)
        XCTAssertEqual(pollCount.value, 3, "Verification must proceed immediately once Spotlight becomes visible")
        let spotlightPollSleeps = pollSleepsNs.value.filter { $0 == DesktopSession.spotlightVerificationPollIntervalNs }
        XCTAssertEqual(spotlightPollSleeps.count, 2, "Should sleep only between failed polls before early success")
    }

    @MainActor
    func testSpotlightFocusVerificationAbortsTrailingTextAndKeysWhenSpotlightNeverAppears() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let pollCount = ReliabilityLockedBox(0)
        let typedTexts = ReliabilityLockedBox<[String]>([])
        let pressedKeys = ReliabilityLockedBox<[String]>([])
        let triggeredHotkeys = ReliabilityLockedBox<[String]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in
                triggeredHotkeys.mutate { $0.append(name) }
                return (true, "Triggered \(name)")
            },
            isSpotlightVisible: {
                pollCount.mutate { $0 += 1 }
                return false
            }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("打开浏览器")
        let initialSent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(
            "hotkey spotlight\nsleep 250\ntext Google Chrome\npress enter\npress cmd+l\ntext https://play2048.co/\npress enter\n"
        ))
        session.dispatchEventForTesting(.responseDone)

        let continuationSent = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(continuationSent)

        XCTAssertEqual(triggeredHotkeys.value, ["spotlight"])
        XCTAssertTrue(typedTexts.value.isEmpty, "Zero text keystrokes must leak into the foreground app when Spotlight fails to appear")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Zero press commands must leak into the foreground app when Spotlight fails to appear")
        XCTAssertGreaterThan(pollCount.value, 1, "Verification must poll across the retry window before aborting")

        let continuation = await transport.sentTurns[1]
        XCTAssertTrue(
            continuation.text.contains(DesktopSession.spotlightVerificationFailureDiagnostic),
            "Continuation Tier-2 header must surface the Spotlight abort diagnostic"
        )
    }

    @MainActor
    func testStandaloneHotkeySpotlightWithoutTrailingKeyboardInputSkipsSpotlightPoll() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        let transport = ReliabilityMockTransport()
        let state = AppState()
        let pollCount = ReliabilityLockedBox(0)

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") },
            isSpotlightVisible: {
                pollCount.mutate { $0 += 1 }
                return false
            }
        )

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let done = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(done)
        XCTAssertEqual(pollCount.value, 1, "Standalone Spotlight checks once before toggling and does not poll")
    }

    @MainActor
    func testAlreadyOpenSpotlightReplacesQueryWithoutTogglingAfterEscape() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        let actions = ReliabilityLockedBox<[String]>([])
        let preReuseThumb = [UInt8](repeating: 80, count: 32 * 20)
        let refreshedThumb: [UInt8] = {
            var buf = [UInt8](repeating: 80, count: 32 * 20)
            for y in 6..<14 {
                for x in 10..<22 {
                    buf[y * 32 + x] = 210
                }
            }
            return buf
        }()
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("Editor", "test.editor", 101) },
            textAction: { text in
                actions.mutate { $0.append(text) }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                actions.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in
                actions.mutate { $0.append(name) }
                return (true, name)
            },
            isSpotlightVisible: { actions.value.last != "enter" },
            streamThumbnail: { actions.value.contains("Query") ? refreshedThumb : preReuseThumb }
        )
        let session = DesktopSession(
            state: AppState(), config: EnvConfig(values: [:]), realtime: ReliabilityMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false), actionGate: ActionGate(), environment: env
        )
        session.spotlightWindowSnapshotProvider = { XCTFail("Bool injection must take precedence"); return nil }
        XCTAssertTrue(session.isSpotlightVisibleForRecheck())
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(
            "press esc\nhotkey spotlight\nsleep 250\ntext Query\npress enter\nstop\n"
        ))
        session.dispatchEventForTesting(.responseDone)
        let done = await waitUntil { !session.isCommandRunnerActive && actions.value.last == "enter" }
        XCTAssertTrue(done)
        XCTAssertEqual(actions.value, ["esc", "cmd+a", "backspace", "Query", "enter"])
        XCTAssertFalse(session.isSpotlightVisibleForRecheck())
    }

    @MainActor
    func testSpotlightReuseRequiresFocusedQueryForEachKeyAndBeforeTrailingText() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        let sequences: [(legacy: Bool, expected: [String])] = [
            (false, ["cmd+a"]), // Focus was lost between selection and deletion.
            (false, ["cmd+a", "backspace"]), // Focus was lost before trailing input.
            (false, ["cmd+a", "backspace", "Query"]), // Do not submit to a different app.
            (false, ["cmd+a", "backspace", "Query", "enter"]),
            (true, ["cmd+a", "backspace", "Query", "enter"])
        ]
        for (legacy, expected) in sequences {
            let actions = ReliabilityLockedBox<[String]>([])
            let transport = ReliabilityMockTransport()
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostApp: { ("Editor", "test.editor", 101) },
                textAction: { text in
                    actions.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { _ in XCTFail("Must not toggle a focused query"); return (false, "unexpected") }
            )
            let session = DesktopSession(
                state: AppState(), config: EnvConfig(values: [:]), realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false), actionGate: ActionGate(), environment: env
            )
            XCTAssertFalse(session.isSpotlightVisibleForRecheck())
            session.spotlightWindowSnapshotProvider = {
                let refreshedDigest = actions.value.contains("Query") ? "Query — Application" : "Previous — Hit"
                if legacy {
                    var snapshot = DesktopSession.SpotlightWindowSnapshot(
                        legacySpotlightWindowIDs: [91],
                        resultDigest: refreshedDigest
                    )
                    snapshot.queryFocus = .window(91)
                    return snapshot
                }
                // A stale Siri window is still visible even when the query field loses focus.
                var snapshot = DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [80, 81],
                    resultDigest: refreshedDigest
                )
                if actions.value.count < expected.count { snapshot.queryFocus = .window(81) }
                return snapshot
            }
            XCTAssertTrue(session.isSpotlightVisibleForRecheck())
            session.submitTextPrompt("Open a search result")
            let sent = await waitUntil { await transport.sentTurns.count == 1 }
            XCTAssertTrue(sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(
                "hotkey spotlight\nsleep 250\ntext Query\npress enter\n"
            ))
            session.dispatchEventForTesting(.responseDone)
            let recovered = await waitUntil { await transport.sentTurns.count == 2 }
            XCTAssertTrue(recovered)
            XCTAssertEqual(actions.value, expected)
        }
    }

    @MainActor
    func testUnfocusedCampoTogglesOnceAndGuardsInputWithoutBlockingEscape() async throws {
        let frame = try makeSolidFrame(tagByte: 180)
        // Window 80 is an unrelated Siri overlay. Only 81 is a fresh result of the hotkey.
        let cases: [(afterHotkey: Set<Int>, escapeBeforeText: String?, expected: [String])] = [
            ([80, 81], nil, ["spotlight", "Query", "enter"]),
            ([80], nil, ["spotlight"]),
            ([], nil, ["spotlight"]),
            ([80], "esc", ["spotlight", "esc"]),
            ([80, 81], "escape", ["spotlight", "escape"])
        ]
        for (afterHotkey, escapeBeforeText, expected) in cases {
            let transport = ReliabilityMockTransport()
            let windows = ReliabilityLockedBox<Set<Int>>([80])
            let actions = ReliabilityLockedBox<[String]>([])
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostApp: { ("Editor", "test.editor", 101) },
                textAction: { text in
                    actions.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append(key) }
                    if key == "esc" || key == "escape" { windows.value = [] }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    actions.mutate { $0.append(name) }
                    windows.value = afterHotkey
                    return (true, name)
                }
            )
            let session = DesktopSession(
                state: AppState(), config: EnvConfig(values: [:]), realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false), actionGate: ActionGate(), environment: env
            )
            session.spotlightWindowSnapshotProvider = {
                var snap = DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: windows.value)
                if windows.value.contains(81) { snap.queryFocus = .window(81) }
                return snap
            }
            session.submitTextPrompt("Open a search result")
            let sent = await waitUntil { await transport.sentTurns.count == 1 }
            XCTAssertTrue(sent)
            let escape = escapeBeforeText.map { "press \($0)\n" } ?? ""
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\n\(escape)text Query\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            let continued = await waitUntil { await transport.sentTurns.count == 2 }
            guard continued else { return XCTFail("No continuation after \(actions.value)") }
            XCTAssertEqual(actions.value, expected, "Post-hotkey windows: \(afterHotkey)")
            let followUp = await transport.sentTurns[1]
            XCTAssertEqual(followUp.text.contains(DesktopSession.spotlightVerificationFailureDiagnostic),
                           !expected.contains("Query"))

            // A failed launch must not leave the new response unable to dismiss an existing overlay.
            if expected == ["spotlight"] {
                session.dispatchEventForTesting(.responseCreated)
                session.dispatchEventForTesting(.assistantTextDelta("press esc\n"))
                session.dispatchEventForTesting(.responseDone)
                let recovered = await waitUntil { await transport.sentTurns.count == 3 }
                XCTAssertTrue(recovered)
                XCTAssertEqual(actions.value, ["spotlight", "esc"])
            }
        }
    }

    func testSpotlightWindowEntryFilterMatchesSearchOverlayAndRejectsTinyStatusItemsAndOtherApps() {
        let validBounds: [String: Any] = [
            "X": 416.0, "Y": 190.0, "Width": 680.0, "Height": 56.0
        ]
        let overlayWindow: [String: Any] = [
            kCGWindowOwnerName as String: "Spotlight",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: validBounds,
        ]
        let localizedChineseOverlayWindow: [String: Any] = [
            kCGWindowOwnerName as String: "聚焦",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: validBounds,
        ]
        let localizedOtherLocaleOverlayWindow: [String: Any] = [
            kCGWindowOwnerName as String: "スポットライト",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: validBounds,
        ]
        let wrongPIDWithEnglishName: [String: Any] = [
            kCGWindowOwnerName as String: "Spotlight",
            kCGWindowOwnerPID as String: NSNumber(value: 9999),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: validBounds,
        ]
        let tinyStatusItem: [String: Any] = [
            kCGWindowOwnerName as String: "聚焦",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 25),
            kCGWindowBounds as String: [
                "X": 1400.0, "Y": 0.0, "Width": 22.0, "Height": 24.0
            ],
        ]
        let transparentSpotlight: [String: Any] = [
            kCGWindowOwnerName as String: "Spotlight",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 0.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: validBounds,
        ]
        let missingBoundsWindow: [String: Any] = [
            kCGWindowOwnerName as String: "Spotlight",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
        ]
        let invalidBoundsWindow: [String: Any] = [
            kCGWindowOwnerName as String: "Spotlight",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: ["Width": "bad"],
        ]
        let negativeLayerWindow: [String: Any] = [
            kCGWindowOwnerName as String: "聚焦",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: -1),
            kCGWindowBounds as String: validBounds,
        ]
        let terminalWindow: [String: Any] = [
            kCGWindowOwnerName as String: "iTerm2",
            kCGWindowOwnerPID as String: NSNumber(value: 8888),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowBounds as String: [
                "X": 0.0, "Y": 25.0, "Width": 1512.0, "Height": 900.0
            ],
        ]

        let spotlightPIDs: Set<pid_t> = [4321]

        // Locale-independent PID matching works for English, Simplified Chinese ("聚焦"), and any other macOS locale.
        XCTAssertTrue(DesktopSession.isSpotlightWindowEntry(overlayWindow, spotlightPIDs: spotlightPIDs))
        XCTAssertTrue(DesktopSession.isSpotlightWindowEntry(localizedChineseOverlayWindow, spotlightPIDs: spotlightPIDs))
        XCTAssertTrue(DesktopSession.isSpotlightWindowEntry(localizedOtherLocaleOverlayWindow, spotlightPIDs: spotlightPIDs))
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(wrongPIDWithEnglishName, spotlightPIDs: spotlightPIDs),
            "Non-Spotlight PID must not match when authoritative spotlightPIDs set is provided"
        )

        // Fallback when spotlightPIDs is empty matches both English "Spotlight" and Simplified Chinese "聚焦".
        XCTAssertTrue(DesktopSession.isSpotlightWindowEntry(overlayWindow))
        XCTAssertTrue(DesktopSession.isSpotlightWindowEntry(localizedChineseOverlayWindow))

        // Tiny status-bar items, transparent windows, missing/invalid bounds (fail-closed), negative layer, and other apps are rejected.
        XCTAssertFalse(DesktopSession.isSpotlightWindowEntry(tinyStatusItem, spotlightPIDs: spotlightPIDs))
        XCTAssertFalse(DesktopSession.isSpotlightWindowEntry(transparentSpotlight, spotlightPIDs: spotlightPIDs))
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(missingBoundsWindow, spotlightPIDs: spotlightPIDs),
            "Missing kCGWindowBounds must fail closed (return false)"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(invalidBoundsWindow, spotlightPIDs: spotlightPIDs),
            "Unparseable kCGWindowBounds must fail closed (return false)"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(negativeLayerWindow, spotlightPIDs: spotlightPIDs),
            "Negative kCGWindowLayer must be rejected"
        )
        XCTAssertFalse(DesktopSession.isSpotlightWindowEntry(terminalWindow, spotlightPIDs: spotlightPIDs))
    }

    func testCampoQueryAcceptsPlainAXTextFieldOnlyInsideTheMatchedOverlay() {
        let overlay = CGRect(x: 400, y: 180, width: 640, height: 57)
        let field = CGRect(x: 440, y: 188, width: 550, height: 40)
        func matches(_ role: String, frame: CGRect? = field, subrole: String? = nil) -> Bool {
            DesktopSession.matchesSpotlightQueryField(in: overlay, frame: frame, role: role, subrole: subrole)
        }

        XCTAssertTrue(matches("AXTextField"))
        XCTAssertTrue(matches("AXSearchField"))
        XCTAssertTrue(matches("AXGroup", subrole: "AXSearchField"))
        XCTAssertFalse(matches("AXButton"))
        XCTAssertFalse(matches("AXTextField", frame: nil))
        XCTAssertFalse(matches("AXTextField", frame: field.offsetBy(dx: 0, dy: 60)))
    }

    func testSpotlightMacOS273CampoWindowEntryAndGeometryAntiFalsePositiveGuards() {
        let screenFrames = [CGRect(x: 0, y: 0, width: 1440, height: 900)] // midX = 720
        let campoPIDs: Set<pid_t> = [5678]
        let spotlightPIDs: Set<pid_t> = [4321]

        // macOS 27.3 `com.apple.campo` Spotlight search bar: Layer 23, 640×57 centered (x=400 -> midX=720), alpha=1.
        let openCampoSpotlight: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 1042),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 400.0, "Y": 180.0, "Width": 640.0, "Height": 57.0],
        ]
        // Closed macOS 27.3 Spotlight bar (`alpha = 0`).
        let closedCampoSpotlight: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 1042),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 0.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 400.0, "Y": 180.0, "Width": 640.0, "Height": 57.0],
        ]
        // Top-right regular Siri popover (narrow width 320, off-center x=1150).
        let topRightSiriPopover: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 2001),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 1150.0, "Y": 40.0, "Width": 320.0, "Height": 180.0],
        ]
        // Wide off-center Siri panel (width 520 >= 480, but midX=1160 is 440pt away from screen midX=720).
        let wideOffCenterSiriPanel: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 2002),
            kCGWindowOwnerName as String: "Siri AI",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 900.0, "Y": 60.0, "Width": 520.0, "Height": 200.0],
        ]
        // Low-layer helper window from `com.apple.campo` (`layer < 20`).
        let lowLayerCampoWindow: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 2003),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 10),
            kCGWindowBounds as String: ["X": 400.0, "Y": 180.0, "Width": 640.0, "Height": 57.0],
        ]
        // Legacy `com.apple.Spotlight` overlay still matches when both PIDs are present.
        let legacySpotlight: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 88),
            kCGWindowOwnerName as String: "聚焦",
            kCGWindowOwnerPID as String: NSNumber(value: 4321),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 20),
            kCGWindowBounds as String: ["X": 380.0, "Y": 190.0, "Width": 680.0, "Height": 56.0],
        ]

        XCTAssertTrue(
            DesktopSession.isSpotlightWindowEntry(
                openCampoSpotlight,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            )
        )
        // Owner-name fallback ("Siri") works when no PID sets are provided.
        XCTAssertTrue(
            DesktopSession.isSpotlightWindowEntry(
                openCampoSpotlight,
                screenFrames: screenFrames
            )
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(
                closedCampoSpotlight,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            ),
            "Closed macOS 27.3 Spotlight bar (alpha=0) must be rejected"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(
                topRightSiriPopover,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            ),
            "Top-right regular Siri popover (width=320, x=1150) must be rejected"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(
                wideOffCenterSiriPanel,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            ),
            "Wide off-center Siri panel beyond 120pt horizontal tolerance must be rejected"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(
                lowLayerCampoWindow,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            ),
            "com.apple.campo window with layer < 20 must be rejected"
        )
        XCTAssertTrue(
            DesktopSession.isSpotlightWindowEntry(
                legacySpotlight,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: screenFrames
            ),
            "Legacy com.apple.Spotlight must still match cleanly alongside com.apple.campo"
        )
    }

    @MainActor
    func testSpotlightPreHotkeySnapshotGuardHandlesFreshCampoPreExistingSiriAndAlreadyOpenLegacy() async throws {
        // Pure Guard 2 truth table.
        XCTAssertTrue(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: DesktopSession.SpotlightWindowSnapshot(),
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [1042])
            ),
            "Fresh macOS 27.3 Spotlight open (wasVisible=false -> isVisible=true) must pass"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001]),
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001])
            ),
            "Pre-existing unrelated Siri window with no new centered Spotlight window must be rejected"
        )
        XCTAssertTrue(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001]),
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001, 1042])
            ),
            "New centered Spotlight window appearing alongside a pre-existing Siri window must pass"
        )
        XCTAssertTrue(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: DesktopSession.SpotlightWindowSnapshot(legacySpotlightWindowIDs: [88]),
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(legacySpotlightWindowIDs: [88])
            ),
            "Already-open legacy Spotlight must proceed cleanly without false aborts"
        )
        XCTAssertFalse(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: nil,
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [1042])
            ),
            "Missing pre-hotkey snapshot (nil) must fail closed for com.apple.campo windows"
        )
        XCTAssertTrue(
            DesktopSession.isSpotlightVisibleAfterHotkey(
                preSnapshot: nil,
                postSnapshot: DesktopSession.SpotlightWindowSnapshot(legacySpotlightWindowIDs: [88])
            ),
            "Legacy com.apple.Spotlight still succeeds even if pre-hotkey snapshot was nil"
        )

        // End-to-end DesktopSession check: pre-existing unrelated Siri window [9001] aborts trailing typing.
        let frame = try makeSolidFrame(tagByte: 180)
        let transport = ReliabilityMockTransport()
        let typedTexts = ReliabilityLockedBox<[String]>([])
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.spotlightWindowSnapshotProvider = {
            DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001])
        }

        session.submitTextPrompt("open notes")
        let initialSent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(initialSent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Notes\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        let abortedContinuation = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(abortedContinuation)
        XCTAssertTrue(typedTexts.value.isEmpty, "Pre-existing unrelated Siri window must abort trailing text")
        let continuation = await transport.sentTurns[1]
        XCTAssertTrue(continuation.text.contains(DesktopSession.spotlightVerificationFailureDiagnostic))

        // Now verify fresh `campo` open ([] pre-hotkey -> [1042] post-hotkey) proceeds cleanly!
        let snapshotCalls = ReliabilityLockedBox(0)
        session.spotlightWindowSnapshotProvider = {
            var idx = 0
            snapshotCalls.mutate {
                $0 += 1
                idx = $0
            }
            // Call 1 is the pre-hotkey snapshot (closed); Call 2+ is post-hotkey (Spotlight opened as 1042 with query focus).
            return idx == 1
                ? DesktopSession.SpotlightWindowSnapshot()
                : DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [1042],
                    queryFocus: .window(1042)
                )
        }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Notes\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let freshPassed = await waitUntil { !session.isCommandRunnerActive && typedTexts.value == ["Notes"] }
        XCTAssertTrue(freshPassed)
    }

    @MainActor
    func testSpotlightStackedOffsetMultiDisplayGuardTransientNilPollAndCrossTurnPersistence() async throws {
        // 1. Stacked horizontally-offset displays:
        //    Top display:    (0, -1080, 1920, 1080) -> midX = 960
        //    Bottom display: (480, 0, 1440, 900)    -> midX = 1200
        //    A side Siri panel on the BOTTOM display at (700, 100, 500, 200) has center = (950, 200).
        //    Its midX (950) is only 10pt from TOP display's midX (960), but its Y (200) lies on the
        //    BOTTOM display where |950 - 1200| = 250 > 120 -> MUST be rejected!
        let stackedFrames = [
            CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            CGRect(x: 480, y: 0, width: 1440, height: 900),
        ]
        let campoPIDs: Set<pid_t> = [5678]
        let bottomSideSiriPanel: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 3001),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 700.0, "Y": 100.0, "Width": 500.0, "Height": 200.0],
        ]
        XCTAssertFalse(
            DesktopSession.isSpotlightWindowEntry(
                bottomSideSiriPanel,
                campoPIDs: campoPIDs,
                screenFrames: stackedFrames
            ),
            "Side Siri panel on bottom display must not match top display's midX"
        )
        // A genuinely centered Spotlight bar on the bottom display (midX = 1200 -> X = 880, W = 640) MUST match.
        let bottomCenteredSpotlight: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 3002),
            kCGWindowOwnerName as String: "Siri",
            kCGWindowOwnerPID as String: NSNumber(value: 5678),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowLayer as String: NSNumber(value: 23),
            kCGWindowBounds as String: ["X": 880.0, "Y": 180.0, "Width": 640.0, "Height": 57.0],
        ]
        XCTAssertTrue(
            DesktopSession.isSpotlightWindowEntry(
                bottomCenteredSpotlight,
                campoPIDs: campoPIDs,
                screenFrames: stackedFrames
            )
        )

        // 2. Transient `nil` WindowServer query failure during polling MUST NOT wipe pre-hotkey [9001]
        //    and cause a subsequent [9001] poll to falsely look like a newly opened Spotlight window.
        let frame = try makeSolidFrame(tagByte: 180)
        let transport = ReliabilityMockTransport()
        let typedTexts = ReliabilityLockedBox<[String]>([])
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostApp: { ("iTerm2", "com.googlecode.iterm2", 101) },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        let pollIndex = ReliabilityLockedBox(0)
        session.spotlightWindowSnapshotProvider = {
            var idx = 0
            pollIndex.mutate {
                $0 += 1
                idx = $0
            }
            // Call 1 (pre-hotkey): pre-existing Siri [9001]
            // Call 2 (poll 0): transient CGWindowListCopyWindowInfo nil failure
            // Call 3+ (poll 1+): same pre-existing Siri [9001]
            if idx == 2 { return nil }
            return DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [9001])
        }

        session.submitTextPrompt("open notes")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        // 3. Also test cross-turn persistence: Turn 1 emits `hotkey spotlight\nsleep 100` (no `stop`),
        //    then the continuation turn emits `text Notes\nstop`. Spotlight verification MUST survive
        //    `sendContinuationTurn` and `.responseCreated` resets and still abort on pre-existing [9001]!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\nsleep 100\n"))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text Notes\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        let s3 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(s3)
        XCTAssertTrue(
            typedTexts.value.isEmpty,
            "Preserved pre-hotkey snapshot across continuation turn and transient nil poll must still reject pre-existing [9001]"
        )
        let abortTurn = await transport.sentTurns[2]
        XCTAssertTrue(abortTurn.text.contains(DesktopSession.spotlightVerificationFailureDiagnostic))

        // 4. End-to-end fail-closed check when the pre-hotkey WindowServer query itself returns `nil`:
        //    even if subsequent polls see a centered Campo window [1042], verification must fail closed
        //    and abort trailing text because pre-existing Siri windows cannot be distinguished.
        let nilPreCalls = ReliabilityLockedBox(0)
        session.spotlightWindowSnapshotProvider = {
            var idx = 0
            nilPreCalls.mutate {
                $0 += 1
                idx = $0
            }
            return idx == 1 ? nil : DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [1042])
        }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Notes\n"))
        session.dispatchEventForTesting(.responseDone)

        let s4 = await waitUntil { await transport.sentTurns.count == 4 }
        XCTAssertTrue(s4)
        XCTAssertTrue(
            typedTexts.value.isEmpty,
            "When pre-hotkey snapshot fails (nil), Campo verification must fail closed and abort trailing text"
        )
        let nilPreAbortTurn = await transport.sentTurns[3]
        XCTAssertTrue(nilPreAbortTurn.text.contains(DesktopSession.spotlightVerificationFailureDiagnostic))
    }

    // MARK: - Issue #29: App-Agnostic Prompt Hardening

    func testSystemPromptGuardsCrossAppBatchingAndConfirmationDialogsAppAgnostically() {
        let disallowedAppNames = ["Teams", "Slack", "Outlook", "WeChat", "Messages", "WhatsApp"]

        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )
            XCTAssertTrue(
                prompt.contains("do NOT blindly batch in-app shortcuts/URLs across the app boundary"),
                "Expected anti-blind-cross-app-batching rule in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("confirmation dialog/modal"),
                "Expected confirmation dialog verification rule in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("until a fresh screenshot confirms the app or dialog state"),
                "Expected fresh-screenshot verification guard before stop in \(format.rawValue) prompt"
            )
            XCTAssertFalse(
                prompt.lowercased().contains("stop for a fresh screenshot"),
                "Must never reintroduce ambiguous 'stop for a fresh screenshot' wording"
            )
            for appName in disallowedAppNames {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(appName),
                    "System prompt (\(format.rawValue)) must remain 100% app-agnostic and never mention \(appName)"
                )
            }
        }
    }
}
