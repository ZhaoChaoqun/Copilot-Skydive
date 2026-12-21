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

    func testRunActionsAndInspectUIModeSchemas() {
        let tools = ToolSchemas.realtimeTools()
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool -> (String, [String: Any])? in
            guard let name = tool["name"] as? String else { return nil }
            return (name, tool)
        })

        // run_actions schema
        let runActions = byName["run_actions"]
        XCTAssertNotNil(runActions, "run_actions must be registered in ToolSchemas.realtimeTools()")
        let params = runActions?["parameters"] as? [String: Any]
        let props = params?["properties"] as? [String: Any]
        XCTAssertNotNil(props?["actions"])
        XCTAssertNotNil(props?["reason"])
        let actionsSchema = props?["actions"] as? [String: Any]
        let itemProps = (actionsSchema?["items"] as? [String: Any])?["properties"] as? [String: Any]
        XCTAssertNotNil(itemProps?["type"])
        XCTAssertNotNil(itemProps?["expect_screen_change"])
        XCTAssertEqual(params?["required"] as? [String], ["actions"])

        // inspect_ui mode enum
        let inspectUI = byName["inspect_ui"]
        let inspectProps = (inspectUI?["parameters"] as? [String: Any])?["properties"] as? [String: Any]
        let modeProp = inspectProps?["mode"] as? [String: Any]
        XCTAssertEqual(modeProp?["enum"] as? [String], ["auto", "full", "diff"])

        // systemPrompt teaches run_actions batching and inspect_ui diff
        let prompt = ToolSchemas.systemPrompt()
        XCTAssertTrue(prompt.contains("run_actions"))
        XCTAssertTrue(prompt.contains("expect_screen_change"))
        XCTAssertTrue(prompt.contains("inspect_ui"))
    }

    // MARK: 2. run_actions Batching — Happy Path, Single Capture, Timings & Telemetry

    @MainActor
    func testRunActionsHappyPathSinglePostCaptureTimingsAndTelemetry() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let captureCounter = Counter()
        let focusCounter = Counter()
        let frame = makeAccelTestFrame()

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_FAST_PATH": "1"]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in
                await captureCounter.increment()
                return frame
            },
            frontmostAppHook: {
                (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201)
            },
            openAppHook: { name in
                await log.append("open_app:\(name)")
                return .success("Activated \(name)")
            },
            typeTextActionHook: { text, submit in
                await log.append("type_text:\(text):submit=\(submit)")
                return true
            },
            pressKeysActionHook: { keys, count in
                await log.append("press_keys:\(keys):x\(count)")
                return true
            },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: {
                await focusCounter.increment()
                return false
            }
        )

        let args: [String: Any] = [
            "reason": "Open Teams search and find Ethan Zhao",
            "actions": [
                ["type": "open_app", "name": "Microsoft Teams"],
                ["type": "press_keys", "keys": "cmd+e"],
                ["type": "wait", "seconds": 0.01],
                ["type": "type_text", "text": "Ethan Zhao", "submit": true],
            ],
        ]

        let output = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-batch-ok",
            name: "run_actions",
            arguments: args
        )
        XCTAssertTrue(output.hasJPEG, "Batch must attach one post-batch screenshot")

        let result = try XCTUnwrap(decodeAccelJSON(output.outputJSON))
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["executed_steps"] as? Int, 4)
        XCTAssertEqual(result["total_steps"] as? Int, 4)
        XCTAssertNil(result["stopped_at_step"])
        XCTAssertEqual(result["saved_round_trips"] as? Int, 3)
        XCTAssertEqual(result["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertNotNil(result["frame_generation"] as? Int)
        XCTAssertNotNil(result["screen_changed"] as? Bool)

        let stepResults = try XCTUnwrap(result["step_results"] as? [[String: Any]])
        XCTAssertEqual(stepResults.count, 4)
        for (idx, step) in stepResults.enumerated() {
            XCTAssertEqual(step["step"] as? Int, idx)
            XCTAssertEqual(step["ok"] as? Bool, true)
            XCTAssertNotNil(step["execution_ms"] as? Double)
        }

        // Exactly ONE post-batch screenshot capture (no mid-batch high-res screenshots)
        let captures = await captureCounter.current()
        XCTAssertEqual(captures, 1, "run_actions must capture only ONE post-batch frame")

        // Exact sequential execution order
        let executed = await log.snapshot()
        XCTAssertEqual(executed, [
            "open_app:Microsoft Teams",
            "press_keys:cmd+e:x1",
            "type_text:Ethan Zhao:submit=true",
        ])

        // CommandTiming recorded on session
        XCTAssertEqual(session.lastBatchTimings.count, 4)
        XCTAssertEqual(session.lastBatchTimings.map(\.type), ["open_app", "press_keys", "wait", "type_text"])

        // SyntheticAppFocusEnforcer ran before mutating steps
        let focusChecks = await focusCounter.current()
        XCTAssertGreaterThanOrEqual(focusChecks, 2)

        // Telemetry contains structured action.batch event
        let logURL = try XCTUnwrap(telemetry.fileURL)
        let logContent = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logContent.contains("\"name\":\"action.batch\""))
        XCTAssertTrue(logContent.contains("\"saved_round_trips\":3"))
    }

    // MARK: 3. run_actions Early Circuit-Breaker Aborts

    @MainActor
    func testRunActionsEarlyAbortOnBlockedDockClickStopsRemainingSteps() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let captureCounter = Counter()
        let gate = ActionGate()
        let frame = makeAccelTestFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2048, height: 1152),
            frameGeneration: gate.currentGeneration
        )

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: gate,
            autoSessionRecording: false,
            captureFrameHook: { _ in
                await captureCounter.increment()
                return frame
            },
            dockCheckHook: { pt in
                pt.y >= 1070
            },
            clickActionHook: { pt, _, _, _ in
                await log.append("click:\(Int(pt.x)),\(Int(pt.y))")
            },
            groundElementHook: { _, _, rx, ry, frame, _, _, _, _ in
                let pt = frame.geometry.toScreen(imgX: rx ?? 640, imgY: ry ?? 710)
                return GroundedPoint(screenPoint: pt, bounds: nil, source: "test-grounder")
            },
            frontmostAppHook: {
                (name: "Safari", bundleID: "com.apple.Safari", pid: 2001)
            },
            typeTextActionHook: { text, _ in
                await log.append("type_text:\(text)")
                return true
            },
            pressKeysActionHook: { keys, _ in
                await log.append("press_keys:\(keys)")
                return true
            },
            ensureExternalFocusHook: { false }
        )

        // Seed a fresh frame so step 1 click can resolve coordinates
        _ = try await runToolCall(on: session, transport: transport, callID: "call-seed", name: "see_screen", arguments: [:])
        let seedCaptures = await captureCounter.current()
        XCTAssertEqual(seedCaptures, 1)

        // Step 0 succeeds (press_keys), Step 1 clicks Dock danger zone (y=710/720 -> screenY=1136 >= 1070 -> blocked), Step 2 must NOT execute
        let args: [String: Any] = [
            "reason": "Press key, click near bottom Dock, then type",
            "actions": [
                ["type": "press_keys", "keys": "cmd+l"],
                ["type": "click", "x": 640, "y": 710, "target": "Bottom item"],
                ["type": "type_text", "text": "MUST_NOT_TYPE", "submit": true],
            ],
        ]

        let batchOut = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-batch-dock",
            name: "run_actions",
            arguments: args
        )
        let result = try XCTUnwrap(decodeAccelJSON(batchOut.outputJSON))

        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["executed_steps"] as? Int, 1)
        XCTAssertEqual(result["total_steps"] as? Int, 3)
        XCTAssertEqual(result["stopped_at_step"] as? Int, 1)
        XCTAssertEqual(result["abort_reason"] as? String, "blocked_dock_click")

        let stepResults = try XCTUnwrap(result["step_results"] as? [[String: Any]])
        XCTAssertEqual(stepResults.count, 2, "Remaining step 2 must not be attempted after step 1 abort")
        XCTAssertEqual(stepResults[1]["blocked"] as? Bool, true)

        let executed = await log.snapshot()
        XCTAssertEqual(executed, ["press_keys:cmd+l"], "Blocked click and subsequent type_text must NOT execute")

        // Only 1 additional post-abort screenshot capture (1 seed + 1 post-abort = 2)
        let totalCaptures = await captureCounter.current()
        XCTAssertEqual(totalCaptures, 2)
    }

    @MainActor
    func testRunActionsEarlyAbortOnPreClickPIDMismatchAndPasswordFieldViaActionGate() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let realGate = ActionGate()
        let frame = makeAccelTestFrame(frameGeneration: realGate.currentGeneration)

        // 1) Pre-click PID mismatch via real ActionGate.verifyClickTarget
        let sessionPID = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: realGate,
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                await log.append("click:\(Int(pt.x)),\(Int(pt.y))")
            },
            groundElementHook: { _, _, rx, ry, frame, _, _, _, _ in
                let pt = frame.geometry.toScreen(imgX: rx ?? 640, imgY: ry ?? 360)
                return GroundedPoint(screenPoint: pt, bounds: nil, source: "test-grounder")
            },
            frontmostAppHook: {
                (name: "Safari", bundleID: "com.apple.Safari", pid: 2001)
            },
            typeTextActionHook: { text, _ in
                await log.append("type_text:\(text)")
                return true
            },
            ensureExternalFocusHook: { false },
            clickTargetGateHook: { pt, expectedPID, target, allowSystemChrome in
                let probe = ClickHitProbe(
                    pid: 9999,
                    role: "AXButton",
                    title: "Notification",
                    bundleID: "com.apple.notificationcenterui",
                    appName: "Notification Center"
                )
                return realGate.verifyClickTarget(
                    at: pt,
                    expectedPID: expectedPID,
                    allowSystemChrome: allowSystemChrome,
                    probe: probe
                )
            }
        )

        _ = try await runToolCall(on: sessionPID, transport: transport, callID: "call-seed-pid", name: "see_screen", arguments: [:])
        let pidOut = try await runToolCall(
            on: sessionPID,
            transport: transport,
            callID: "call-pid-mismatch",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "click", "x": 640, "y": 360, "target": "Search button"],
                    ["type": "type_text", "text": "MUST_NOT_TYPE"],
                ],
            ]
        )

        let pidResult = try XCTUnwrap(decodeAccelJSON(pidOut.outputJSON))
        XCTAssertEqual(pidResult["ok"] as? Bool, false)
        XCTAssertEqual(pidResult["stopped_at_step"] as? Int, 0)
        XCTAssertEqual(pidResult["abort_reason"] as? String, ActionGateDecision.BlockReason.hitTargetMismatch.rawValue)
        let pidLog = await log.snapshot()
        XCTAssertEqual(pidLog, [], "PID mismatch must prevent click and all later steps")

        // 2) Password field hard block via real ActionGate.verifyTextInputTarget
        let passwordGate = ActionGate()
        let sessionPwd = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: passwordGate,
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame(frameGeneration: passwordGate.currentGeneration) },
            frontmostAppHook: {
                (name: "Safari", bundleID: "com.apple.Safari", pid: 2001)
            },
            typeTextActionHook: { text, _ in
                await log.append("type_text:\(text)")
                return true
            },
            pressKeysActionHook: { keys, _ in
                await log.append("press_keys:\(keys)")
                return true
            },
            ensureExternalFocusHook: { false },
            textInputGateHook: { expectedPID in
                let secureField = FocusedControlInfo(
                    pid: 2001,
                    role: "AXTextField",
                    subrole: "AXSecureTextField",
                    isValueSettable: true,
                    isEditable: true,
                    title: "Password"
                )
                return passwordGate.verifyTextInputTarget(focusedControl: secureField, expectedPID: expectedPID)
            }
        )

        let pwdOut = try await runToolCall(
            on: sessionPwd,
            transport: transport,
            callID: "call-pwd-block",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "type_text", "text": "s3cr3t"],
                    ["type": "press_keys", "keys": "return"],
                ],
            ]
        )

        let pwdResult = try XCTUnwrap(decodeAccelJSON(pwdOut.outputJSON))
        XCTAssertEqual(pwdResult["ok"] as? Bool, false)
        XCTAssertEqual(pwdResult["stopped_at_step"] as? Int, 0)
        XCTAssertEqual(pwdResult["abort_reason"] as? String, ActionGateDecision.BlockReason.securePasswordField.rawValue)
        let pwdLog = await log.snapshot()
        XCTAssertEqual(pwdLog, [], "Secure password field must block type_text and subsequent return key")
    }

    @MainActor
    func testRunActionsEarlyAbortOnStaleFrameAfterAppSwitch() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let gate = ActionGate()

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: gate,
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame(frameGeneration: gate.currentGeneration) },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                await log.append("click:\(Int(pt.x)),\(Int(pt.y))")
            },
            frontmostAppHook: {
                (name: "Notes", bundleID: "com.apple.Notes", pid: 3300)
            },
            openAppHook: { name in
                await log.append("open_app:\(name)")
                return .success("Activated \(name)")
            },
            ensureExternalFocusHook: { false }
        )

        // Capture frame at generation G
        _ = try await runToolCall(on: session, transport: transport, callID: "call-seed-gen", name: "see_screen", arguments: [:])

        // Step 0 open_app bumps generation to G+1; Step 1 click uses stale pre-switch frame -> stale_frame block
        let out = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-stale-click",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "open_app", "name": "Notes"],
                    ["type": "click", "x": 500, "y": 300, "target": "Old coordinate"],
                ],
            ]
        )

        let result = try XCTUnwrap(decodeAccelJSON(out.outputJSON))
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["stopped_at_step"] as? Int, 1)
        XCTAssertEqual(result["abort_reason"] as? String, ActionGateDecision.BlockReason.staleFrame.rawValue)
        let executed = await log.snapshot()
        XCTAssertEqual(executed, ["open_app:Notes"], "Click on stale pre-switch frame must be blocked")
    }

    @MainActor
    func testRunActionsEarlyAbortOnFailedStep() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let frame = makeAccelTestFrame()

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: {
                (name: "Finder", bundleID: "com.apple.finder", pid: 100)
            },
            openAppHook: { name in
                await log.append("open_app:\(name)")
                return .failure(NSError(domain: "Test", code: 404, userInfo: [NSLocalizedDescriptionKey: "App not installed"]))
            },
            pressKeysActionHook: { keys, _ in
                await log.append("press_keys:\(keys)")
                return true
            },
            ensureExternalFocusHook: { false }
        )

        let out = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-batch-fail",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "open_app", "name": "NonExistentApp"],
                    ["type": "press_keys", "keys": "cmd+e"],
                ],
            ]
        )

        let result = try XCTUnwrap(decodeAccelJSON(out.outputJSON))
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["executed_steps"] as? Int, 0)
        XCTAssertEqual(result["stopped_at_step"] as? Int, 0)
        XCTAssertEqual(result["abort_reason"] as? String, "open_app_failed")
        let executed = await log.snapshot()
        XCTAssertEqual(executed, ["open_app:NonExistentApp"])
    }

    @MainActor
    func testRunActionsEarlyAbortOnUserInterruptReleasesHeldInputs() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        final class LockedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let checkCounter = LockedCounter()
        let frame = makeAccelTestFrame()
        let gate = ActionGate()

        // Simulate a held Cmd modifier prior to interruption
        gate.inputTracker.recordModifiersDown(.maskCommand)
        XCTAssertTrue(gate.inputTracker.hasHeldInputs)

        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: gate,
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: {
                (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201)
            },
            pressKeysActionHook: { keys, _ in
                await log.append("press_keys:\(keys)")
                return true
            },
            interruptCheckHook: {
                return checkCounter.next() >= 2 ? "User double-pressed Escape" : nil
            },
            ensureExternalFocusHook: { false }
        )

        let out = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-batch-interrupt",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "press_keys", "keys": "cmd+e"],
                    ["type": "press_keys", "keys": "cmd+a"],
                    ["type": "press_keys", "keys": "return"],
                ],
            ]
        )

        let result = try XCTUnwrap(decodeAccelJSON(out.outputJSON))
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["executed_steps"] as? Int, 1)
        XCTAssertEqual(result["stopped_at_step"] as? Int, 1)
        XCTAssertEqual(result["abort_reason"] as? String, "interrupted")
        let executed = await log.snapshot()
        XCTAssertEqual(executed, ["press_keys:cmd+e"])
        XCTAssertFalse(gate.inputTracker.hasHeldInputs, "Held modifiers/buttons must be released atomically on abort")
    }

    @MainActor
    func testRunActionsExpectScreenChangeAbortsWhenUnchangedAndProceedsWhenChanged() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let frame = makeAccelTestFrame()

        // Case A: luma unchanged -> aborts after step 0, skips step 1
        let transportAbort = AccelMockTransport()
        let logAbort = ActionLog()
        let sessionAbort = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transportAbort,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: {
                (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201)
            },
            typeTextActionHook: { text, _ in
                await logAbort.append("type_text:\(text)")
                return true
            },
            pressKeysActionHook: { keys, _ in
                await logAbort.append("press_keys:\(keys)")
                return true
            },
            lumaChangedHook: { false },
            ensureExternalFocusHook: { false }
        )

        let abortOut = try await runToolCall(
            on: sessionAbort,
            transport: transportAbort,
            callID: "call-luma-abort",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "press_keys", "keys": "cmd+e", "expect_screen_change": true],
                    ["type": "type_text", "text": "Ethan", "submit": true],
                ],
            ]
        )

        let abortResult = try XCTUnwrap(decodeAccelJSON(abortOut.outputJSON))
        XCTAssertEqual(abortResult["ok"] as? Bool, false)
        XCTAssertEqual(abortResult["stopped_at_step"] as? Int, 0)
        XCTAssertEqual(abortResult["abort_reason"] as? String, "expect_screen_change_unmet")
        let abortExecuted = await logAbort.snapshot()
        XCTAssertEqual(abortExecuted, ["press_keys:cmd+e"])

        // Case B: luma changed -> executes both steps
        let transportOk = AccelMockTransport()
        let logOk = ActionLog()
        let sessionOk = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transportOk,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: {
                (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201)
            },
            typeTextActionHook: { text, _ in
                await logOk.append("type_text:\(text)")
                return true
            },
            pressKeysActionHook: { keys, _ in
                await logOk.append("press_keys:\(keys)")
                return true
            },
            lumaChangedHook: { true },
            ensureExternalFocusHook: { false }
        )

        let okOut = try await runToolCall(
            on: sessionOk,
            transport: transportOk,
            callID: "call-luma-ok",
            name: "run_actions",
            arguments: [
                "actions": [
                    ["type": "press_keys", "keys": "cmd+e", "expect_screen_change": true],
                    ["type": "type_text", "text": "Ethan", "submit": true],
                ],
            ]
        )

        let okResult = try XCTUnwrap(decodeAccelJSON(okOut.outputJSON))
        XCTAssertEqual(okResult["ok"] as? Bool, true)
        XCTAssertEqual(okResult["executed_steps"] as? Int, 2)
        let okExecuted = await logOk.snapshot()
        XCTAssertEqual(okExecuted, ["press_keys:cmd+e", "type_text:Ethan"])
    }

    @MainActor
    func testRunActionsRejectsEmptyAndOversizedBatches() async throws {
        let (telemetry, store, _) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let session = AgentSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame() },
            frontmostAppHook: { (name: "Safari", bundleID: "com.apple.Safari", pid: 10) }
        )

        let emptyOut = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-empty",
            name: "run_actions",
            arguments: ["actions": []]
        )
        let emptyResult = try XCTUnwrap(decodeAccelJSON(emptyOut.outputJSON))
        XCTAssertEqual(emptyResult["ok"] as? Bool, false)

        let nineSteps: [[String: Any]] = (0..<9).map { _ in ["type": "wait", "seconds": 0.01] }
        let tooManyOut = try await runToolCall(
            on: session,
            transport: transport,
            callID: "call-too-many",
            name: "run_actions",
            arguments: ["actions": nineSteps]
        )
        let tooManyResult = try XCTUnwrap(decodeAccelJSON(tooManyOut.outputJSON))
        XCTAssertEqual(tooManyResult["ok"] as? Bool, false)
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

    func testSyntheticAppFocusEnforcerReactivatesExternalApp() {
        // Case 1: External app already frontmost -> no reactivation needed
        var reactivatedCount = 0
        let didReactivateExternal = SyntheticAppFocusEnforcer.ensureExternalAppFocused(
            isSelfFrontmost: { false },
            reactivateExternalApp: {
                reactivatedCount += 1
                return true
            },
            settleUs: 0
        )
        XCTAssertFalse(didReactivateExternal)
        XCTAssertEqual(reactivatedCount, 0)

        // Case 2: CopilotSkydive itself is frontmost -> reactivates last external app
        let didReactivateSelf = SyntheticAppFocusEnforcer.ensureExternalAppFocused(
            isSelfFrontmost: { true },
            reactivateExternalApp: {
                reactivatedCount += 1
                return true
            },
            settleUs: 0
        )
        XCTAssertTrue(didReactivateSelf)
        XCTAssertEqual(reactivatedCount, 1)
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

    // MARK: 6. FastPathCommandRouter — Browsers, Universal Scroll/Undo, Strict Rejection & AgentSession Wiring

    func testFastPathBrowserShortcutsHitOnlyForBrowsers() {
        let browsers: [(name: String, bundleID: String)] = [
            ("Safari", "com.apple.Safari"),
            ("Google Chrome", "com.google.Chrome"),
            ("Microsoft Edge", "com.microsoft.edgemac"),
            ("Arc", "company.thebrowser.Browser"),
            ("Firefox", "org.mozilla.firefox"),
        ]

        let cases: [(String, String)] = [
            ("刷新", "cmd+r"),
            ("refresh", "cmd+r"),
            ("reload", "cmd+r"),
            ("后退", "cmd+["),
            ("go back", "cmd+["),
            ("前进", "cmd+]"),
            ("go forward", "cmd+]"),
            ("新建标签页", "cmd+t"),
            ("new tab", "cmd+t"),
            ("关闭标签页", "cmd+w"),
            ("close tab", "cmd+w"),
        ]

        for app in browsers {
            XCTAssertTrue(FastPathCommandRouter.isBrowserApp(bundleID: app.bundleID, appName: app.name))
            for (input, expectedKeys) in cases {
                let cmd = FastPathCommandRouter.match(input, frontmostBundleID: app.bundleID, frontmostAppName: app.name)
                XCTAssertEqual(cmd?.action, .pressKeys(expectedKeys), "'\(input)' in \(app.name) should map to \(expectedKeys)")
            }
        }

        // Non-browser apps must strictly reject browser shortcuts
        let nonBrowsers: [(name: String, bundleID: String)] = [
            ("Microsoft Teams", "com.microsoft.teams2"),
            ("Code", "com.microsoft.VSCode"),
            ("Finder", "com.apple.finder"),
            ("Notes", "com.apple.Notes"),
        ]
        for app in nonBrowsers {
            XCTAssertFalse(FastPathCommandRouter.isBrowserApp(bundleID: app.bundleID, appName: app.name))
            for (input, _) in cases {
                XCTAssertNil(
                    FastPathCommandRouter.match(input, frontmostBundleID: app.bundleID, frontmostAppName: app.name),
                    "Browser shortcut '\(input)' must NOT match in non-browser \(app.name)"
                )
            }
        }
    }

    func testFastPathUniversalScrollAndUndo() {
        for phrase in ["往下滚", "向下滚动", "scroll down", "Scroll Down!"] {
            XCTAssertEqual(
                FastPathCommandRouter.match(phrase, frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Microsoft Teams")?.action,
                .scroll(dx: 0, dy: 420)
            )
        }
        for phrase in ["往上滚", "向上滚动", "scroll up"] {
            XCTAssertEqual(
                FastPathCommandRouter.match(phrase, frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Microsoft Teams")?.action,
                .scroll(dx: 0, dy: -420)
            )
        }
        for phrase in ["撤销", "undo", "Undo."] {
            XCTAssertEqual(
                FastPathCommandRouter.match(phrase, frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Microsoft Teams")?.action,
                .pressKeys("cmd+z")
            )
        }
    }

    func testFastPathStrictlyRejectsCompoundNegatedAmbiguousAndWaitingInput() {
        let mustReject: [String] = [
            "刷新后把内容发给Ethan",
            "不要关闭标签页",
            "别刷新",
            "don't refresh",
            "do not close tab",
            "refresh and click login",
            "scroll down to the bottom and take a screenshot",
            "undo the last message and type hello",
            "要不要刷新？",
            "can you refresh?",
            "刷新一下然后看看新闻",
            "new tab github.com",
            "go back twice",
            "hello",
            "",
        ]

        for phrase in mustReject {
            XCTAssertNil(
                FastPathCommandRouter.match(phrase, frontmostBundleID: "com.google.Chrome", frontmostAppName: "Google Chrome"),
                "Ambiguous/compound/negated phrase '\(phrase)' must fall through to LLM"
            )
        }

        // Bypass when waiting_input task exists
        XCTAssertNil(
            FastPathCommandRouter.match(
                "刷新",
                frontmostBundleID: "com.google.Chrome",
                frontmostAppName: "Google Chrome",
                hasWaitingInputTask: true
            )
        )
    }

    @MainActor
    func testAgentSessionFastPathZeroLLMRTTAndTaskStateMachineBypass() async throws {
        let (telemetry, store, dir) = try makeTempTelemetryAndStore()
        let transport = AccelMockTransport()
        let log = ActionLog()
        let appState = AppState()

        let session = AgentSession(
            state: appState,
            config: EnvConfig(values: ["SKYDIVE_FAST_PATH": "1"]),
            realtime: transport,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame() },
            frontmostAppHook: { (name: "Google Chrome", bundleID: "com.google.Chrome", pid: 2) },
            pressKeysActionHook: { keys, count in
                await log.append("press_keys:\(keys):x\(count)")
                return true
            },
            scrollActionHook: { _, dx, dy in
                await log.append("scroll:\(dx),\(dy)")
            },
            ensureExternalFocusHook: { false }
        )

        func waitUntil(timeout: TimeInterval = 3.0, condition: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTFail("Timed out waiting for condition")
        }

        // 1) Unambiguous "刷新" in Chrome -> executes locally with ZERO LLM RTT
        session.submitTextPrompt("刷新")
        try await waitUntil { await log.snapshot().count == 1 && appState.phase == .idle }
        let afterRefresh = await log.snapshot()
        XCTAssertEqual(afterRefresh, ["press_keys:cmd+r:x1"])
        let llmTextsAfterRefresh = await transport.sentUserTexts.count
        let llmRespAfterRefresh = await transport.createResponseCount
        XCTAssertEqual(llmTextsAfterRefresh, 0, "Fast-path must NOT call LLM")
        XCTAssertEqual(llmRespAfterRefresh, 0)

        // 2) Universal "scroll down" -> executes locally with ZERO LLM RTT
        session.submitTextPrompt("scroll down")
        try await waitUntil { await log.snapshot().count == 2 && appState.phase == .idle }
        let afterScroll = await log.snapshot()
        XCTAssertEqual(afterScroll, ["press_keys:cmd+r:x1", "scroll:0,420"])
        let llmTextsAfterScroll = await transport.sentUserTexts.count
        XCTAssertEqual(llmTextsAfterScroll, 0)

        // 3) Compound sentence -> falls through to LLM
        session.submitTextPrompt("刷新后把内容发给Ethan")
        try await waitUntil { await transport.sentUserTexts.count == 1 }
        let firstLLMText = await transport.sentUserTexts.first?.text ?? ""
        XCTAssertTrue(firstLLMText.contains("刷新后把内容发给Ethan"))

        // 4) Active waiting_input task in main's TaskStateMachine -> fast-path bypassed, routed to LLM
        _ = try session.taskStateMachine.createTask(
            title: "等待用户确认发送对象",
            description: "确认后发送 Teams 消息",
            initialState: .waitingInput
        )
        session.submitTextPrompt("刷新")
        try await waitUntil { await transport.sentUserTexts.count == 2 }
        let localCountWithWaiting = await log.snapshot().count
        XCTAssertEqual(localCountWithWaiting, 2, "Fast-path action must NOT run when waiting_input task exists")

        // 5) Disabled via SKYDIVE_FAST_PATH=0 -> routed to LLM
        let disabledTransport = AccelMockTransport()
        let disabledLog = ActionLog()
        let disabledStore = try TaskStore(path: dir.appendingPathComponent("disabled-tasks.sqlite3"))
        let disabledSession = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_FAST_PATH": "0"]),
            realtime: disabledTransport,
            telemetry: telemetry,
            taskStore: disabledStore,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in makeAccelTestFrame() },
            frontmostAppHook: { (name: "Google Chrome", bundleID: "com.google.Chrome", pid: 2) },
            pressKeysActionHook: { keys, count in
                await disabledLog.append("press_keys:\(keys):x\(count)")
                return true
            },
            ensureExternalFocusHook: { false }
        )
        disabledSession.submitTextPrompt("刷新")
        try await waitUntil { await disabledTransport.sentUserTexts.count == 1 }
        let disabledLocalCount = await disabledLog.snapshot().count
        XCTAssertEqual(disabledLocalCount, 0)
    }
}
