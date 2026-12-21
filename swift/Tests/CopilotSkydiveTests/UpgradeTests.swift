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

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputs.append(ToolOutputCall(
            callID: callID,
            outputJSON: outputJSON,
            hasJPEG: attachedJPEG != nil,
            triggerResponse: triggerResponse
        ))
        if triggerResponse {
            createResponseCount += 1
        }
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

    // MARK: P0-1 DesktopActions main-thread clipboard safety & tokenization

    @MainActor
    func testDesktopActionsClipboardSafeFromMainAndBackgroundThreads() async {
        // Use an isolated named pasteboard so `swift test` never pollutes the user's real macOS clipboard.
        let pbRawName = "skydive-test-\(UUID().uuidString)"
        let pb = NSPasteboard(name: .init(pbRawName))
        defer { pb.releaseGlobally() }

        let sentinel = "skydive-prior-clipboard-\(UUID().uuidString)"
        let originalSnapshot = DesktopActions.snapshotPasteboard(pasteboard: pb)
        let seedChangeCount = DesktopActions.setClipboardString(sentinel, pasteboard: pb)
        defer {
            DesktopActions.restorePasteboard(originalSnapshot, ifChangeCountEquals: seedChangeCount, pasteboard: pb)
        }

        // 1. Direct call from @MainActor MUST NOT deadlock (was SIGILL via DispatchQueue.main.sync)
        var observedOnMain: String?
        DesktopActions.withTemporaryClipboardString("temp-from-main", pasteboard: pb) {
            observedOnMain = pb.string(forType: .string)
        }
        XCTAssertEqual(observedOnMain, "temp-from-main")
        XCTAssertEqual(pb.string(forType: .string), sentinel)

        // 2. Call from background input queue MUST also safely touch pasteboard and restore
        let observedOffMain: String? = await DesktopActions.performOffMain {
            XCTAssertFalse(Thread.isMainThread)
            let bgPB = DesktopActions.runOnMainSync { NSPasteboard(name: .init(pbRawName)) }
            var seen: String?
            DesktopActions.withTemporaryClipboardString("temp-from-bg", pasteboard: bgPB) {
                seen = DesktopActions.runOnMainSync {
                    bgPB.string(forType: .string)
                }
            }
            return seen
        }
        XCTAssertEqual(observedOffMain, "temp-from-bg")
        XCTAssertEqual(pb.string(forType: .string), sentinel)
    }

    func testDesktopActionsTokenizeTypeText() {
        XCTAssertEqual(DesktopActions.tokenizeTypeText(""), [])
        XCTAssertEqual(DesktopActions.tokenizeTypeText("Hello 世界"), [.text("Hello 世界")])
        XCTAssertEqual(
            DesktopActions.tokenizeTypeText("line1\nline2\tcol2\r\n\n"),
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
        let ranOnBackground = await DesktopActions.performOffMain {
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

    // MARK: P0-3 & P0-5 Serial tool queue, interrupt cancellation & screenshot closed loop

    @MainActor
    func testSerialToolQueueExecutesSequentiallyAndTriggersSingleResponse() async throws {
        let mockRT = MockRealtimeTransport()
        let recorder = ConcurrencyRecorder()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()

        let session = AgentSession(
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

        // Server starts one response emitting 3 tool calls in a single turn
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.functionCall(callID: "c1", name: "custom", argumentsJSON: "{\"id\":\"t1\"}"))
        session.dispatchEventForTesting(.functionCall(callID: "c2", name: "custom", argumentsJSON: "{\"id\":\"t2\"}"))
        session.dispatchEventForTesting(.functionCall(callID: "c3", name: "custom", argumentsJSON: "{\"id\":\"t3\"}"))
        session.dispatchEventForTesting(.responseDone)

        // Wait until queue drains cleanly
        for _ in 0..<60 {
            if !session.isToolRunnerActive && session.pendingToolCount == 0 {
                let outputs = await mockRT.toolOutputs
                let creates = await mockRT.createResponseCount
                if outputs.count == 3 && creates >= 1 { break }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let maxConcurrent = await recorder.maxInFlight
        let order = await recorder.executionOrder
        let outputs = await mockRT.toolOutputs
        let createCount = await mockRT.createResponseCount

        XCTAssertEqual(maxConcurrent, 1, "Tool calls must NEVER execute concurrently")
        XCTAssertEqual(order, ["t1", "t2", "t3"], "Tool calls must run in strict FIFO order")
        XCTAssertEqual(outputs.map(\.callID), ["c1", "c2", "c3"])
        XCTAssertTrue(outputs.allSatisfy { !$0.triggerResponse }, "Individual tool outputs must defer response.create until queue drains")
        XCTAssertEqual(createCount, 1, "Exactly one response.create must be sent after draining the tool batch")
    }

    @MainActor
    func testInterruptCancelsQueuedToolsAndSendsCancelResponse() async throws {
        let mockRT = MockRealtimeTransport()
        let recorder = ConcurrencyRecorder()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()

        let session = AgentSession(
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
        session.dispatchEventForTesting(.functionCall(callID: "c1", name: "custom", argumentsJSON: "{\"id\":\"a1\"}"))
        session.dispatchEventForTesting(.functionCall(callID: "c2", name: "custom", argumentsJSON: "{\"id\":\"a2\"}"))
        session.dispatchEventForTesting(.functionCall(callID: "c3", name: "custom", argumentsJSON: "{\"id\":\"a3\"}"))

        // Let a1 start, then interrupt immediately
        try await Task.sleep(nanoseconds: 35_000_000)
        session.interrupt()

        try await Task.sleep(nanoseconds: 120_000_000)

        let order = await recorder.executionOrder
        let cancelCount = await mockRT.cancelResponseCount
        let createCount = await mockRT.createResponseCount
        let outputs = await mockRT.toolOutputs

        XCTAssertEqual(session.pendingToolCount, 0)
        XCTAssertFalse(session.isToolRunnerActive)
        XCTAssertEqual(order, ["a1"], "Queued tools a2 and a3 must not start after interrupt()")
        XCTAssertEqual(outputs.count, 0, "Cancelled tool output must not be posted after interrupt()")
        XCTAssertGreaterThanOrEqual(cancelCount, 1)
        XCTAssertEqual(createCount, 0)
    }

    @MainActor
    func testVoiceFirstTurnAttachesScreenshotAndSessionUpdateDisablesAutoCreateResponse() async throws {
        let cfg = EnvConfig.load(searchPaths: [])
        for isVoiceLive in [true, false] {
            let payload = RealtimeClient.makeSessionUpdatePayload(config: cfg, isVoiceLive: isVoiceLive)
            let sessionObj = payload["session"] as? [String: Any]
            let turnDet = sessionObj?["turn_detection"] as? [String: Any]
            XCTAssertEqual(turnDet?["create_response"] as? Bool, false, "Voice turn_detection.create_response must be false")
        }

        let mockRT = MockRealtimeTransport()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()
        let session = AgentSession(
            state: state,
            realtime: mockRT,
            telemetry: telemetry,
            captureFrameHook: { _ in makeSyntheticFrame() }
        )

        session.dispatchEventForTesting(.speechStopped)

        for _ in 0..<40 {
            if await mockRT.createResponseCount >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let attachments = await mockRT.screenAttachments
        let creates = await mockRT.createResponseCount
        XCTAssertEqual(attachments.count, 1, "speechStopped must attach a fresh screenshot before response.create")
        XCTAssertTrue(attachments[0].caption.contains("[Frontmost app:"))
        XCTAssertEqual(creates, 1)
    }

    @MainActor
    func testSubmitTextReleasesFocusAndAttachesScreenshot() async throws {
        let mockRT = MockRealtimeTransport()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let state = AppState()
        var releasedFocus = false
        state.onReleaseFocus = { releasedFocus = true }

        let session = AgentSession(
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
        XCTAssertTrue(texts[0].text.contains("[Frontmost app:"))
    }

    func testRealtimeScreenshotPruningKeepsLatestLimit() {
        var tracked: [String] = []
        XCTAssertEqual(RealtimeClient.itemsToPrune(existingIDs: &tracked, newID: "img_1", keepLimit: 2), [])
        XCTAssertEqual(RealtimeClient.itemsToPrune(existingIDs: &tracked, newID: "img_2", keepLimit: 2), [])
        XCTAssertEqual(RealtimeClient.itemsToPrune(existingIDs: &tracked, newID: "img_3", keepLimit: 2), ["img_1"])
        XCTAssertEqual(RealtimeClient.itemsToPrune(existingIDs: &tracked, newID: "img_4", keepLimit: 2), ["img_2"])
        XCTAssertEqual(tracked, ["img_3", "img_4"])
    }

    // MARK: P0-4 Short/numeric protection, ambiguity guard & CloudGrounder

    func testElementGrounderShortAndNumericFalsePositiveProtection() {
        XCTAssertTrue(ElementGrounder.isShortOrNumeric("2"))
        XCTAssertTrue(ElementGrounder.isShortOrNumeric("23"))
        XCTAssertTrue(ElementGrounder.isShortOrNumeric("OK"))
        XCTAssertFalse(ElementGrounder.isShortOrNumeric("Calendar"))

        // Short numeric labels must NOT falsely match longer years, dates, or timestamps
        XCTAssertNil(ElementGrounder.matchTextScore(candidate: "2026", needle: "2"))
        XCTAssertNil(ElementGrounder.matchTextScore(candidate: "12:00", needle: "2"))
        XCTAssertNil(ElementGrounder.matchTextScore(candidate: "2026-02-23", needle: "23"))
        XCTAssertNil(ElementGrounder.matchTextScore(candidate: "12:23 PM", needle: "23"))

        // Exact & clean word-boundary matches still score high
        XCTAssertEqual(ElementGrounder.matchTextScore(candidate: "23", needle: "23"), 100.0)
        XCTAssertNotNil(ElementGrounder.matchTextScore(candidate: "Fri 23", needle: "23"))
    }

    func testElementGrounderAmbiguityGuardAndSpatialDisambiguation() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let left23 = UIElementInfo(
            id: 1, role: "AXButton", subrole: "", label: "23", value: "",
            frame: CGRect(x: 100, y: 200, width: 32, height: 32), focused: false, enabled: true
        )
        let right23 = UIElementInfo(
            id: 2, role: "AXButton", subrole: "", label: "23", value: "",
            frame: CGRect(x: 860, y: 200, width: 32, height: 32), focused: false, enabled: true
        )

        // Ambiguous duplicate without directional hint -> nil (fall back to Cloud VLM)
        let ambiguous = ElementGrounder.rankAXElements(
            [left23, right23],
            needle: "23",
            fullQuery: "23",
            hints: ElementGrounder.SpatialHints(),
            screenRect: screen
        )
        XCTAssertNil(ambiguous, "Spatially distinct tied candidates without directional hint must return nil")

        // Adding spatial hint disambiguates deterministically
        let leftPick = ElementGrounder.rankAXElements(
            [left23, right23],
            needle: "23",
            fullQuery: "23 left",
            hints: ElementGrounder.parseSpatialHints("23 on the left"),
            screenRect: screen
        )
        XCTAssertEqual(leftPick?.id, 1)

        // Co-located elements (<= 24pt apart, e.g. label inside button) are NOT ambiguous
        let nestedLabel = UIElementInfo(
            id: 3, role: "AXButton", subrole: "", label: "Send", value: "",
            frame: CGRect(x: 500, y: 500, width: 64, height: 30), focused: false, enabled: true
        )
        let nestedInner = UIElementInfo(
            id: 4, role: "AXButton", subrole: "", label: "Send", value: "",
            frame: CGRect(x: 504, y: 502, width: 60, height: 26), focused: false, enabled: true
        )
        let colocatedPick = ElementGrounder.rankAXElements(
            [nestedLabel, nestedInner],
            needle: "Send",
            fullQuery: "Send",
            hints: ElementGrounder.SpatialHints(),
            screenRect: screen
        )
        XCTAssertNotNil(colocatedPick)

        // OCR ambiguity guard + excludeImagePoints
        let geo = DisplayGeometry(displayID: 1, originX: 0, originY: 0, screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720)
        let ocr1 = OCRBlock(text: "23", imageRect: CGRect(x: 80, y: 120, width: 24, height: 18), confidence: 0.99)
        let ocr2 = OCRBlock(text: "23", imageRect: CGRect(x: 780, y: 120, width: 24, height: 18), confidence: 0.99)
        XCTAssertNil(ElementGrounder.rankOCRBlocks([ocr1, ocr2], needle: "23", hints: .init(), geo: geo))

        // Excluding the first coordinate leaves the second unambiguous
        let afterExclude = ElementGrounder.rankOCRBlocks(
            [ocr1, ocr2],
            needle: "23",
            hints: .init(),
            geo: geo,
            excludeImagePoints: [ocr1.center]
        )
        XCTAssertEqual(afterExclude?.imageRect.minX, 780)
    }

    func testCloudGrounderDeploymentChainAndCoordinateParsing() {
        let deps = CloudGrounder.resolveDeployments(
            from: "holo:mlx-community/holo-1.5, chat:gpt-5.4 , zoom:gpt-5.4-mini, none, off, gpt-5.4"
        )
        XCTAssertEqual(deps, ["gpt-5.4", "gpt-5.4-mini"])
        XCTAssertEqual(CloudGrounder.resolveDeployments(from: "holo:local-only"), [])
        XCTAssertEqual(CloudGrounder.resolveDeployments(from: nil), [])

        XCTAssertEqual(
            CloudGrounder.parseCoordinates(from: "```json\n{\"x\": 420, \"y\": 185}\n```"),
            CGPoint(x: 420, y: 185)
        )
        XCTAssertEqual(
            CloudGrounder.parseCoordinates(from: "The button is centered at {\"x\": 64.4, \"y\": 99.6}."),
            CGPoint(x: 64, y: 100)
        )
        XCTAssertNil(CloudGrounder.parseCoordinates(from: "{\"x\": -1, \"y\": -1}"))
        XCTAssertNil(CloudGrounder.parseCoordinates(from: "no json here"))
    }

    func testCloudGrounderRulerGridAndZoomCropMapping() {
        let base = makeSolidCGImage(width: 640, height: 480, r: 1.0, g: 1.0, b: 1.0)
        guard let gridded = CloudGrounder.drawRulerGrid(on: base, step: 100) else {
            return XCTFail("drawRulerGrid returned nil")
        }
        XCTAssertEqual(gridded.width, 640)
        XCTAssertEqual(gridded.height, 480)

        // Read back pixel on vertical grid line x=100, y=250 (away from edge labels) and verify red stroke
        var rgba = [UInt8](repeating: 0, count: 640 * 480 * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &rgba,
            width: 640,
            height: 480,
            bitsPerComponent: 8,
            bytesPerRow: 640 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(gridded, in: CGRect(x: 0, y: 0, width: 640, height: 480))
        let offset = (250 * 640 + 100) * 4
        let red = rgba[offset]
        let green = rgba[offset + 1]
        let blue = rgba[offset + 2]
        XCTAssertGreaterThan(Int(red), Int(green) + 40, "Grid line pixel must be visibly red (r=\(red) g=\(green) b=\(blue))")
        XCTAssertGreaterThan(Int(red), Int(blue) + 40)

        // Zoom crop clamping + inverse coordinate mapping
        let topLeftCrop = CloudGrounder.zoomCropRect(around: CGPoint(x: 20, y: 15), imageSize: CGSize(width: 1280, height: 720))
        XCTAssertEqual(topLeftCrop, CGRect(x: 0, y: 0, width: 480, height: 270))

        let bottomRightCrop = CloudGrounder.zoomCropRect(around: CGPoint(x: 1270, y: 710), imageSize: CGSize(width: 1280, height: 720))
        XCTAssertEqual(bottomRightCrop, CGRect(x: 800, y: 450, width: 480, height: 270))

        let centerCrop = CloudGrounder.zoomCropRect(around: CGPoint(x: 600, y: 350), imageSize: CGSize(width: 1280, height: 720))
        XCTAssertEqual(centerCrop, CGRect(x: 360, y: 215, width: 480, height: 270))

        let mapped = CloudGrounder.mapZoomedPoint(CGPoint(x: 500, y: 250), cropRect: centerCrop, zoom: 2.5)
        XCTAssertEqual(mapped, CGPoint(x: 560, y: 315))

        let zoomed = CloudGrounder.cropAndZoom(image: base, cropRect: CGRect(x: 100, y: 80, width: 200, height: 100), zoom: 2.5)
        XCTAssertEqual(zoomed?.width, 500)
        XCTAssertEqual(zoomed?.height, 250)

        let prompt = CloudGrounder.buildPrompt(
            target: "23 in mini calendar",
            width: 1280,
            height: 720,
            isZoomCrop: false,
            excludeCoords: [CGPoint(x: 410, y: 220)]
        )
        XCTAssertTrue(prompt.contains("(410, 220)"))
        XCTAssertTrue(prompt.contains("NO effect"))
    }

    // MARK: P0-6 Unrestricted permissions & defaults

    func testUnrestrictedPromptAndDefaults() {
        let cfg = EnvConfig.load(searchPaths: [])
        XCTAssertFalse(cfg.strictSafety, "strictSafety must default to false (unrestricted UI)")
        XCTAssertEqual(cfg.keepScreenshots, 2, "keepScreenshots should default to 2")

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertFalse(prompt.contains("NEVER send external messages"))
        XCTAssertFalse(prompt.contains("without explicit user confirmation"))
        XCTAssertTrue(prompt.contains("Full desktop UI permissions are explicitly enabled"))
        XCTAssertTrue(prompt.contains("escalate: true"))

        let clickTool = ToolSchemas.realtimeTools().first { ($0["name"] as? String) == "click" }
        let params = clickTool?["parameters"] as? [String: Any]
        let props = params?["properties"] as? [String: Any]
        XCTAssertNotNil(props?["escalate"], "click tool must expose escalate parameter")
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
        XCTAssertTrue(url.lastPathComponent.contains("-swift-"))
        XCTAssertTrue(url.lastPathComponent.hasSuffix(".jsonl"))

        logger.logSessionStart(backend: "azure-voicelive", grounder: "chat:gpt-5.4")
        let turn = logger.newTurn(source: "text", prompt: "Click 23", frontmostApp: "Microsoft Teams")
        XCTAssertEqual(turn, 1)
        logger.logUserInput(source: "text", text: "Click 23", isFinal: true)
        logger.logGrounding(target: "23", source: "cloud-vlm:gpt-5.4", ms: 412.3, ok: true, x: 420, y: 215, escalate: true)
        logger.logToolCall(
            name: "click",
            ms: 520.6,
            ok: true,
            source: "cloud-vlm:gpt-5.4",
            x: 420,
            y: 215,
            screenChanged: true,
            frontmostApp: "Microsoft Teams",
            target: "23"
        )
        logger.logAssistantReply("Switched to April 23.")
        logger.logError("sample err", context: "unitTest")

        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 7)

        let records: [[String: Any]] = try lines.map { line in
            let data = Data(line.utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(records.map { $0["name"] as? String }, [
            "session.start", "turn.start", "user.input", "ground", "action.exec", "assistant.reply", "error"
        ])
        XCTAssertEqual(records[4]["source"] as? String, "cloud-vlm:gpt-5.4")
        XCTAssertEqual(records[4]["screen_changed"] as? Bool, true)
        XCTAssertEqual(records[4]["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(records[5]["reply"] as? String, "Switched to April 23.")

        // Disabled logger writes nothing
        let disabled = TelemetryLogger(directory: tmpDir, enabledOverride: false, keepTextOverride: true)
        XCTAssertNil(disabled.fileURL)

        // Redacted text logger omits free-text fields while retaining structured metrics
        let redacted = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: false)
        redacted.logUserInput(source: "text", text: "secret text")
        redacted.logAssistantReply("secret reply")
        let redactedURL = try XCTUnwrap(redacted.fileURL)
        let redactedLines = try String(contentsOf: redactedURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(redactedLines.count, 2)
        let r0 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(redactedLines[0].utf8)) as? [String: Any])
        let r1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(redactedLines[1].utf8)) as? [String: Any])
        XCTAssertNil(r0["transcript"])
        XCTAssertNil(r1["reply"])
        XCTAssertEqual(r1["chars"] as? Int, "secret reply".count)
    }
}
