import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Local Test Helpers

private actor AccelMockTransport: RealtimeTransport {
    struct ToolOutput: Sendable {
        let callID: String
        let outputJSON: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    struct SentUserText: Sendable {
        let text: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    var isConnected = true
    var toolOutputs: [ToolOutput] = []
    var sentUserTexts: [SentUserText] = []
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {}
    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentUserTexts.append(SentUserText(text: text, hasJPEG: attachedJPEG != nil, triggerResponse: triggerResponse))
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputs.append(
            ToolOutput(callID: callID, outputJSON: outputJSON, hasJPEG: attachedJPEG != nil, triggerResponse: triggerResponse)
        )
        if triggerResponse { createResponseCount += 1 }
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

private actor ActionLog {
    var entries: [String] = []

    func append(_ entry: String) {
        entries.append(entry)
    }

    func snapshot() -> [String] {
        entries
    }
}

private actor Counter {
    var value = 0

    @discardableResult
    func increment() -> Int {
        value += 1
        return value
    }

    func current() -> Int { value }
}

private func makeAccelTestFrame(
    screenRect: CGRect = CGRect(x: 0, y: 0, width: 2048, height: 1152),
    imageWidth: Int = 1280,
    imageHeight: Int = 720,
    fillLuma: UInt8 = 36,
    frameGeneration: UInt64 = 0
) -> CapturedFrame {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: imageWidth,
        height: imageHeight,
        bitsPerComponent: 8,
        bytesPerRow: imageWidth * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let c = CGFloat(fillLuma) / 255.0
    ctx.setFillColor(CGColor(red: c, green: c, blue: c, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    let img = ctx.makeImage()!
    let geo = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: screenRect.minX,
        originY: screenRect.minY,
        screenWidth: screenRect.width,
        screenHeight: screenRect.height,
        imageWidth: imageWidth,
        imageHeight: imageHeight
    )
    return CapturedFrame(
        cgImage: img,
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9]),
        geometry: geo,
        thumbnail: [UInt8](repeating: fillLuma, count: 64 * 36),
        capturedAt: CFAbsoluteTimeGetCurrent(),
        frameGeneration: frameGeneration
    )
}

private func encodeAccelJSON(_ obj: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: obj)
    return String(decoding: data, as: UTF8.self)
}

private func decodeAccelJSON(_ json: String) -> [String: Any]? {
    guard let data = json.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

@MainActor
private func runToolCall(
    on session: AgentSession,
    transport: AccelMockTransport,
    callID: String,
    name: String,
    arguments: [String: Any],
    timeoutSeconds: TimeInterval = 4.0
) async throws -> AccelMockTransport.ToolOutput {
    let priorCount = await transport.toolOutputs.count
    let argsJSON = try encodeAccelJSON(arguments)
    session.dispatchEventForTesting(.functionCall(callID: callID, name: name, argumentsJSON: argsJSON))

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        let outputs = await transport.toolOutputs
        if outputs.count > priorCount && !session.isToolRunnerActive {
            return outputs[outputs.count - 1]
        }
        try await Task.sleep(nanoseconds: 15_000_000)
    }
    XCTFail("Timed out waiting for tool call \(name) (\(callID))")
    throw NSError(domain: "CommandAccelerationTests", code: 1)
}

// MARK: - Computer Commands Execution Acceleration Tests

final class CommandAccelerationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        AXInspector.shared.resetDiffHistory()
        AXInspector.shared.invalidateCache()
        super.tearDown()
    }

    private func makeTempTelemetryAndStore() throws -> (TelemetryLogger, TaskStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-accel-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let telemetry = TelemetryLogger(
            directory: dir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false
        )
        let store = try TaskStore(path: dir.appendingPathComponent("tasks.sqlite3"))
        return (telemetry, store, dir)
    }

    // MARK: 1. Tool Schemas & System Prompt

    func testInspectUIModeSchemaAndLegacyToolsPurged() {
        let tools = ToolSchemas.realtimeTools()
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool -> (String, [String: Any])? in
            guard let name = tool["name"] as? String else { return nil }
            return (name, tool)
        })

        // Purged legacy black-box tools
        XCTAssertNil(byName["run_actions"])
        XCTAssertNil(byName["see_screen"])
        XCTAssertNil(byName["menu_action"])
        XCTAssertNil(byName["manage_windows"])
        XCTAssertNil(byName["read_text"])

        // inspect_ui mode enum
        let inspectUI = byName["inspect_ui"]
        let inspectProps = (inspectUI?["parameters"] as? [String: Any])?["properties"] as? [String: Any]
        let modeProp = inspectProps?["mode"] as? [String: Any]
        XCTAssertEqual(modeProp?["enum"] as? [String], ["auto", "full", "diff"])

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertTrue(prompt.contains("inspect_ui"))
    }

    // MARK: 4. ClickPacing, Pre-Click Cursor Sleep & SyntheticAppFocusEnforcer

    @MainActor
    func testClickPacingPresetsAndPreClickCursorSleep() {
        XCTAssertEqual(ClickPacing.fast.preClickSettleUs, 10_000)
        XCTAssertEqual(ClickPacing.fast.mouseDownHoldUs, 14_000)
        XCTAssertEqual(ClickPacing.fast.interClickDelayUs, 18_000)
        XCTAssertEqual(ClickPacing.fast.postClickSettleUs, 12_000)
        XCTAssertEqual(ClickPacing.fast.singleClickOverheadUs, 36_000)
        XCTAssertEqual(ClickPacing.fast.doubleClickOverheadUs, 68_000)

        XCTAssertEqual(ClickPacing.deliberate.singleClickOverheadUs, 78_000)
        XCTAssertLessThan(ClickPacing.fast.singleClickOverheadUs, ClickPacing.deliberate.singleClickOverheadUs)
        XCTAssertEqual(AgentSession.preClickCursorSleepNs, 35_000_000)
    }

    func testSyntheticAppFocusEnforcerReactivatesExternalApp() async {
        actor Counter {
            var count = 0
            func inc() { count += 1 }
        }
        // Case 1: External app already frontmost -> no reactivation needed
        let counter = Counter()
        let didReactivateExternal = await SyntheticAppFocusEnforcer.ensureExternalAppFocusedAsync(
            isSelfFrontmost: { false },
            reactivateExternalApp: {
                await counter.inc()
                return true
            },
            settleUs: 0
        )
        XCTAssertFalse(didReactivateExternal)
        let countAfterExternal = await counter.count
        XCTAssertEqual(countAfterExternal, 0)

        // Case 2: CopilotSkydive itself is frontmost -> reactivates last external app
        let didReactivateSelf = await SyntheticAppFocusEnforcer.ensureExternalAppFocusedAsync(
            isSelfFrontmost: { true },
            reactivateExternalApp: {
                await counter.inc()
                return true
            },
            settleUs: 0
        )
        XCTAssertTrue(didReactivateSelf)
        let countAfterSelf = await counter.count
        XCTAssertEqual(countAfterSelf, 1)
    }

    // MARK: 5. AXInspector URL Shortener & AXTreeDiffEngine

    func testURLShortenerCompactsLongAndTrackingURLs() {
        let longURL = "https://www.google.com/search?q=copilot+skydive+swift&oq=copilot+skydive&sourceid=chrome&ie=UTF-8&utm_source=test&utm_medium=cpc#top"
        let shortened = AXInspector.shortenURL(longURL)
        XCTAssertTrue(shortened.hasPrefix("www.google.com/search"))
        XCTAssertFalse(shortened.contains("utm_source"))
        XCTAssertFalse(shortened.contains("sourceid=chrome"))
        XCTAssertLessThan(shortened.count, longURL.count / 2)

        let longPathURL = "https://github.com/ZhaoChaoqun/Copilot-Skydive/blob/main/swift/Sources/CopilotSkydive/Agent/AgentSession.swift"
        let shortenedPath = AXInspector.shortenURL(longPathURL, maxLength: 48)
        XCTAssertLessThanOrEqual(shortenedPath.count, 48)
        XCTAssertTrue(shortenedPath.hasPrefix("github.com/"))

        // Short plain text is untouched
        XCTAssertEqual(AXInspector.shortenURL("Send message"), "Send message")

        // Mixed label containing an embedded tracking URL compacts only the URL
        let mixed = "Open https://docs.microsoft.com/en-us/azure/ai-services/speech-service/overview?pivots=programming-language-swift&foo=bar&baz=qux now"
        let shortenedMixed = AXInspector.shortenURL(mixed)
        XCTAssertTrue(shortenedMixed.hasPrefix("Open docs.microsoft.com/"))
        XCTAssertTrue(shortenedMixed.hasSuffix(" now"))
        XCTAssertFalse(shortenedMixed.contains("pivots="))
    }

    func testAXTreeDiffEngineDetectsAddedChangedRemovedAndResetsOnPIDSwitch() {
        let engine = AXTreeDiffEngine()

        let baseElements: [UIElementInfo] = [
            UIElementInfo(id: 1, role: "AXButton", label: "Back", value: "", frame: CGRect(x: 10, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 2, role: "AXButton", label: "Forward", value: "", frame: CGRect(x: 46, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 3, role: "AXTextField", label: "Address", value: "github.com", frame: CGRect(x: 90, y: 40, width: 600, height: 28)),
            UIElementInfo(id: 4, role: "AXButton", label: "Reload", value: "", frame: CGRect(x: 700, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 5, role: "AXButton", label: "Bookmarks", value: "", frame: CGRect(x: 740, y: 40, width: 80, height: 28)),
            UIElementInfo(id: 6, role: "AXButton", label: "Settings", value: "", frame: CGRect(x: 830, y: 40, width: 70, height: 28)),
            UIElementInfo(id: 7, role: "AXButton", label: "Downloads", value: "", frame: CGRect(x: 910, y: 40, width: 80, height: 28)),
            UIElementInfo(id: 8, role: "AXButton", label: "Extensions", value: "", frame: CGRect(x: 1000, y: 40, width: 80, height: 28)),
        ]

        // 1) First inspect for PID 500 -> full
        let first = engine.recordAndRender(pid: 500, elements: baseElements, mode: .auto)
        XCTAssertEqual(first.format, "full")
        XCTAssertTrue(first.text.contains("#1 Button \"Back\""))

        // 2) Second inspect for SAME PID 500 with 1 changed, 1 removed, 1 added (3/8 < 60%) -> auto diff
        let nextElements: [UIElementInfo] = [
            UIElementInfo(id: 1, role: "AXButton", label: "Back", value: "", frame: CGRect(x: 10, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 2, role: "AXButton", label: "Forward", value: "", frame: CGRect(x: 46, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 3, role: "AXTextField", label: "Address", value: "apple.com", frame: CGRect(x: 90, y: 40, width: 600, height: 28)),
            UIElementInfo(id: 4, role: "AXButton", label: "Reload", value: "", frame: CGRect(x: 700, y: 40, width: 32, height: 28)),
            UIElementInfo(id: 5, role: "AXButton", label: "Bookmarks", value: "", frame: CGRect(x: 740, y: 40, width: 80, height: 28)),
            UIElementInfo(id: 6, role: "AXButton", label: "Settings", value: "", frame: CGRect(x: 830, y: 40, width: 70, height: 28)),
            UIElementInfo(id: 7, role: "AXButton", label: "Downloads", value: "", frame: CGRect(x: 910, y: 40, width: 80, height: 28)),
            // #8 Extensions (x=1000) removed; #8 Save added at distinct slot (x=1120)
            UIElementInfo(id: 8, role: "AXButton", label: "Save", value: "", frame: CGRect(x: 1120, y: 40, width: 60, height: 28)),
        ]
        let second = engine.recordAndRender(pid: 500, elements: nextElements, mode: .auto)
        XCTAssertEqual(second.format, "diff")
        XCTAssertEqual(second.addedCount, 1)
        XCTAssertEqual(second.changedCount, 1)
        XCTAssertEqual(second.removedCount, 1)
        XCTAssertTrue(second.text.contains("+ #8 Button \"Save\""))
        XCTAssertTrue(second.text.contains("~ #3 TextField \"Address\""))
        XCTAssertTrue(second.text.contains("- #8 Button \"Extensions\""))

        // 3) Explicit mode=.full forces full listing even on identical PID
        let forcedFull = engine.recordAndRender(pid: 500, elements: nextElements, mode: .full)
        XCTAssertEqual(forcedFull.format, "full")

        // 4) Large change (>= 60%) under auto falls back to full
        let replacedElements: [UIElementInfo] = (1...8).map { i in
            UIElementInfo(id: i, role: "AXButton", label: "CompletelyNew\(i)", value: "", frame: CGRect(x: CGFloat(i * 50), y: 100, width: 40, height: 28))
        }
        let largeDiff = engine.recordAndRender(pid: 500, elements: replacedElements, mode: .auto)
        XCTAssertEqual(largeDiff.format, "full", "Auto mode must fall back to full when diff >= 60% of elements")

        // 5) PID switch resets to full
        let switchedPID = engine.recordAndRender(pid: 999, elements: replacedElements, mode: .auto)
        XCTAssertEqual(switchedPID.format, "full", "PID switch must reset diff baseline and emit full list")
    }

    @MainActor
    func testAgentSessionInspectUIIncrementalDiffAndCachePreservation() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let callIndex = Counter()

        let base: [UIElementInfo] = (1...8).map { i in
            UIElementInfo(id: i, role: "AXButton", label: "Item \(i)", value: "", frame: CGRect(x: CGFloat(i * 60), y: 80, width: 50, height: 28))
        }
        var updatedDraft = base
        updatedDraft[2] = UIElementInfo(id: 3, role: "AXButton", label: "Item 3", value: "Selected", frame: CGRect(x: 180, y: 80, width: 50, height: 28))
        let updated = updatedDraft

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame() },
            frontmostAppHook: { (name: "Safari", bundleID: "com.apple.Safari", pid: 777) },
            inspectUIHook: { _, _, _ in
                let idx = await callIndex.increment()
                return idx == 1 ? base : updated
            }
        )

        // First inspect_ui -> format: "full"
        let out1 = try await runToolCall(on: session, transport: transport, callID: "call-ui-1", name: "inspect_ui", arguments: [:])
        let r1 = try XCTUnwrap(decodeAccelJSON(out1.outputJSON))
        XCTAssertEqual(r1["format"] as? String, "full")
        XCTAssertEqual(r1["count"] as? Int, 8)

        // Second inspect_ui (same PID, 1 changed / 8 total) -> format: "diff"
        let out2 = try await runToolCall(on: session, transport: transport, callID: "call-ui-2", name: "inspect_ui", arguments: [:])
        let r2 = try XCTUnwrap(decodeAccelJSON(out2.outputJSON))
        XCTAssertEqual(r2["format"] as? String, "diff")
        XCTAssertEqual(r2["changed_count"] as? Int, 1)
        XCTAssertEqual(r2["added_count"] as? Int, 0)
        XCTAssertEqual(r2["removed_count"] as? Int, 0)
        // Full #id cache lookup remains valid even for unchanged elements omitted from diff text
        XCTAssertEqual(AXInspector.shared.cachedElement(byID: 1)?.label, "Item 1")
        XCTAssertEqual(AXInspector.shared.cachedElement(byID: 3)?.value, "Selected")

        // Third inspect_ui with explicit mode="full" -> format: "full"
        let out3 = try await runToolCall(on: session, transport: transport, callID: "call-ui-3", name: "inspect_ui", arguments: ["mode": "full"])
        let r3 = try XCTUnwrap(decodeAccelJSON(out3.outputJSON))
        XCTAssertEqual(r3["format"] as? String, "full")
    }
}
