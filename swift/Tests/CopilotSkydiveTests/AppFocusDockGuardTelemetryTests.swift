import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Local test helpers

private actor MockSessionTransport: RealtimeTransport {
    struct ToolOutput: Sendable {
        let callID: String
        let outputJSON: String
        let hasJPEG: Bool
    }

    var isConnected = true
    var toolOutputs: [ToolOutput] = []
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {}
    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputs.append(ToolOutput(callID: callID, outputJSON: outputJSON, hasJPEG: attachedJPEG != nil))
    }
    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

private actor ClickRecorder {
    var clicks: [(point: CGPoint, button: String, count: Int)] = []

    func record(point: CGPoint, button: String, count: Int) {
        clicks.append((point, button, count))
    }

    func total() -> Int { clicks.count }
}

private func makeSyntheticFrame(
    screenRect: CGRect = CGRect(x: 0, y: 0, width: 2048, height: 1152),
    imageWidth: Int = 1280,
    imageHeight: Int = 720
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
    ctx.setFillColor(CGColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0))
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
        thumbnail: [UInt8](repeating: 32, count: 64 * 36),
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

private func decodeJSONDict(_ json: String) -> [String: Any]? {
    guard let data = json.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Tests for Fixes 1, 2, and 3

final class AppFocusDockGuardTelemetryTests: XCTestCase {

    // MARK: Fix 1 — Regular app candidate selection & open_app window verification

    func testSelectRunningAppCandidateFiltersHelpersAndPrefersExactMatch() {
        let candidates: [RunningAppCandidate] = [
            // Background helper/WebView/Widget processes that must NEVER be matched
            RunningAppCandidate(
                pid: 1401,
                localizedName: "Microsoft Teams WebView",
                bundleIdentifier: "com.microsoft.teams2.helper.webview",
                bundleURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app/Contents/Helpers/Microsoft Teams WebView.app"),
                activationPolicy: .accessory
            ),
            RunningAppCandidate(
                pid: 1402,
                localizedName: "Microsoft Teams ModuleHost",
                bundleIdentifier: "com.microsoft.teams2.modulehost",
                activationPolicy: .prohibited
            ),
            RunningAppCandidate(
                pid: 1403,
                localizedName: "ThemeWidgetControlViewService (Microsoft Teams)",
                bundleIdentifier: "com.apple.widgetkit.teams",
                activationPolicy: .accessory
            ),
            // Terminated regular app must also be ignored
            RunningAppCandidate(
                pid: 1300,
                localizedName: "Microsoft Teams",
                bundleIdentifier: "com.microsoft.teams2",
                activationPolicy: .regular,
                isTerminated: true
            ),
            // Fuzzy longer regular variant appearing BEFORE the exact regular app
            RunningAppCandidate(
                pid: 2222,
                localizedName: "Microsoft Teams Preview",
                bundleIdentifier: "com.microsoft.teams2.preview",
                bundleURL: URL(fileURLWithPath: "/Applications/Microsoft Teams Preview.app"),
                activationPolicy: .regular
            ),
            // True target regular app
            RunningAppCandidate(
                pid: 1361,
                localizedName: "Microsoft Teams",
                bundleIdentifier: "com.microsoft.teams2",
                bundleURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app"),
                activationPolicy: .regular
            ),
            // Chinese-localized Calendar app whose bundle name is "Calendar.app"
            RunningAppCandidate(
                pid: 1500,
                localizedName: "日历",
                bundleIdentifier: "com.apple.iCal",
                bundleURL: URL(fileURLWithPath: "/System/Applications/Calendar.app"),
                activationPolicy: .regular
            ),
        ]

        // Exact localizedName beats earlier helpers and earlier fuzzy "Preview" variant
        let teams = DesktopActions.selectRunningAppCandidate(named: "Microsoft Teams", from: candidates)
        XCTAssertEqual(teams?.pid, 1361)

        // Exact bundleIdentifier matches directly
        let byBundle = DesktopActions.selectRunningAppCandidate(named: "com.microsoft.teams2.preview", from: candidates)
        XCTAssertEqual(byBundle?.pid, 2222)

        // Fuzzy query matches shortest regular app name, never helpers
        let fuzzyTeams = DesktopActions.selectRunningAppCandidate(named: "Teams", from: candidates)
        XCTAssertEqual(fuzzyTeams?.pid, 1361)

        // English bundle stem matches Chinese-localized regular app
        let calendar = DesktopActions.selectRunningAppCandidate(named: "Calendar", from: candidates)
        XCTAssertEqual(calendar?.pid, 1500)

        // Helper-only candidate list returns nil so openApp falls back to launching the real app
        let helpersOnly = candidates.filter { $0.activationPolicy != .regular }
        XCTAssertNil(DesktopActions.selectRunningAppCandidate(named: "Microsoft Teams", from: helpersOnly))
    }

    func testEvaluateOpenAppStatusReportsVisibilityOtherDisplayAndAntiDockWarnings() {
        let primaryDisplay = CGRect(x: 0, y: 0, width: 2048, height: 1152)

        // Case A: Failed to take focus (Calendar still frontmost) AND 0 visible Teams windows
        let failed = AgentSession.evaluateOpenAppStatus(
            requestedApp: "Microsoft Teams",
            resolvedPID: 1361,
            resolvedAppName: "Microsoft Teams",
            frontmost: (name: "日历", bundleID: "com.apple.iCal", pid: 1500),
            windows: [
                WindowEntry(appName: "日历", pid: 1500, title: "2026年12月", frame: CGRect(x: 120, y: 80, width: 1200, height: 800), isFrontmost: true)
            ],
            capturedDisplayRect: primaryDisplay
        )
        XCTAssertEqual(failed["frontmost_app"] as? String, "日历")
        XCTAssertEqual(failed["target_app_frontmost"] as? Bool, false)
        XCTAssertEqual(failed["visible_window_count"] as? Int, 0)
        XCTAssertEqual(failed["window_on_other_display"] as? Bool, false)
        let warnA = failed["warning"] as? String ?? ""
        XCTAssertTrue(warnA.contains("Dock"), "Must explicitly forbid clicking the Dock when target app has no visible window")
        XCTAssertTrue(warnA.contains("manage_windows"), "Must instruct model to retry manage_windows or notify user")

        // Case B: Target app is frontmost, but its only on-screen window lives on secondary display
        let otherDisplayStatus = AgentSession.evaluateOpenAppStatus(
            requestedApp: "Microsoft Teams",
            resolvedPID: 1361,
            resolvedAppName: "Microsoft Teams",
            frontmost: (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 1361),
            windows: [
                WindowEntry(appName: "Microsoft Teams", pid: 1361, title: "Calendar | Microsoft Teams", frame: CGRect(x: 2100, y: 60, width: 1600, height: 960), isFrontmost: true)
            ],
            capturedDisplayRect: primaryDisplay
        )
        XCTAssertEqual(otherDisplayStatus["target_app_frontmost"] as? Bool, true)
        XCTAssertEqual(otherDisplayStatus["visible_window_count"] as? Int, 0)
        XCTAssertEqual(otherDisplayStatus["window_on_other_display"] as? Bool, true)
        XCTAssertEqual(otherDisplayStatus["other_display_frame"] as? [Int], [2100, 60, 1600, 960])
        XCTAssertNotNil(otherDisplayStatus["warning"])

        // Case C: Target app is frontmost with 2 visible windows on captured display -> no warning
        let healthy = AgentSession.evaluateOpenAppStatus(
            requestedApp: "Microsoft Teams",
            resolvedPID: 1361,
            resolvedAppName: "Microsoft Teams",
            frontmost: (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 1361),
            windows: [
                WindowEntry(appName: "Microsoft Teams", pid: 1361, title: "Calendar | Microsoft Teams", frame: CGRect(x: 80, y: 50, width: 1400, height: 900), isFrontmost: true),
                WindowEntry(appName: "Microsoft Teams", pid: 1361, title: "Chat", frame: CGRect(x: 200, y: 120, width: 800, height: 600), isFrontmost: true)
            ],
            capturedDisplayRect: primaryDisplay
        )
        XCTAssertEqual(healthy["target_app_frontmost"] as? Bool, true)
        XCTAssertEqual(healthy["visible_window_count"] as? Int, 2)
        XCTAssertEqual(healthy["window_on_other_display"] as? Bool, false)
        XCTAssertNil(healthy["warning"])
    }

    @MainActor
    func testAgentSessionOpenAppToolReportsVisibilityStatusAndWarning() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-openapp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            directory: tmpDir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true
        )
        let transport = MockSessionTransport()
        let frame = makeSyntheticFrame()
        let session = AgentSession(
            state: AppState(),
            realtime: transport,
            telemetry: telemetry,
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("日历", "com.apple.iCal", 1500) },
            activeWindowHook: { _ in nil },
            openAppHook: { name in .success("Activated \(name)") },
            listWindowsHook: { [] }
        )

        session.dispatchEventForTesting(.functionCall(
            callID: "call-open-teams",
            name: "open_app",
            argumentsJSON: #"{"name":"Microsoft Teams"}"#
        ))

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let outputs = await transport.toolOutputs
            if !outputs.isEmpty && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.toolOutputs
        XCTAssertEqual(outputs.count, 1)
        let payload = decodeJSONDict(outputs[0].outputJSON)
        XCTAssertEqual(payload?["ok"] as? Bool, true)
        XCTAssertEqual(payload?["frontmost_app"] as? String, "日历")
        XCTAssertEqual(payload?["target_app_frontmost"] as? Bool, false)
        XCTAssertEqual(payload?["visible_window_count"] as? Int, 0)
        XCTAssertEqual(payload?["window_on_other_display"] as? Bool, false)
        XCTAssertTrue((payload?["warning"] as? String ?? "").contains("Dock"))
    }

    // MARK: Fix 2 — System Dock coordinate guard, CloudGrounder no-window prompt, & AgentSession click hard-block

    func testIsPointInSystemDockCoversBottomLeftRightMenuBarWindowAndMultiDisplay() {
        // 1. Bottom Dock (reproduces live incident: 2048x1152 display, AppKit visibleFrame.minY = 82, top menu bar = 33)
        let mainFrame = CGRect(x: 0, y: 0, width: 2048, height: 1152)
        let bottomDockVisible = CGRect(x: 0, y: 82, width: 2048, height: 1037)
        // Exact incident click point (629, 1110) must be classified as Dock
        XCTAssertTrue(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 629, y: 1110),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Exact boundary y = 1152 - 82 = 1070 -> Dock; y = 1069 -> normal window
        XCTAssertTrue(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 629, y: 1070),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 629, y: 1069),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Normal window interior -> false
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 629, y: 500),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Top macOS menu bar (y < 33) -> NOT Dock
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 629, y: 12),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))

        // 2. Left Dock (76pt wide on left, 25pt menu bar at top)
        let fullHD = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftDockVisible = CGRect(x: 76, y: 0, width: 1844, height: 1055)
        XCTAssertTrue(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 32, y: 540),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 80, y: 540),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 32, y: 10),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))

        // 3. Right Dock (76pt wide on right, 25pt menu bar at top)
        let rightDockVisible = CGRect(x: 0, y: 0, width: 1844, height: 1055)
        XCTAssertTrue(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 1890, y: 540),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 1840, y: 540),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(
            CGPoint(x: 1890, y: 10),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))

        // 4. Multi-display: primary has no bottom Dock; secondary to the right has 80pt bottom Dock
        let screens = [
            ElementGrounder.ScreenMetrics(
                frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
                visibleFrame: CGRect(x: 0, y: 0, width: 2048, height: 1119)
            ),
            ElementGrounder.ScreenMetrics(
                frame: CGRect(x: 2048, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 2048, y: 80, width: 1920, height: 975)
            ),
        ]
        // Primary bottom edge has no Dock
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(CGPoint(x: 600, y: 1120), screens: screens))
        // Secondary CG Y spans [72, 1152]; its 80pt bottom Dock spans [1072, 1152]
        XCTAssertTrue(ElementGrounder.isPointInSystemDock(CGPoint(x: 2500, y: 1120), screens: screens))
        XCTAssertFalse(ElementGrounder.isPointInSystemDock(CGPoint(x: 2500, y: 600), screens: screens))

        // 5. System-chrome allow-through predicate
        XCTAssertFalse(ElementGrounder.targetsSystemChrome("Calendar / 日历"))
        XCTAssertTrue(ElementGrounder.targetsSystemChrome("macOS Dock 中的日历图标"))
        XCTAssertTrue(ElementGrounder.targetsSystemChrome("程序坞上的 Safari"))
    }

    func testCloudGrounderNoWindowPromptForbidsDockAndParsesFoundFalse() {
        let prompt = CloudGrounder.buildPrompt(
            target: "Calendar / 日历",
            width: 1280,
            height: 720,
            isZoomCrop: false,
            excludeCoords: [],
            frontmostApp: "Microsoft Teams",
            activeWindowImageRect: nil
        )
        XCTAssertTrue(prompt.contains("No visible window"), "Must warn VLM when activeWindowImageRect is nil")
        XCTAssertTrue(prompt.contains("NEVER click icons in the macOS Dock"))
        XCTAssertTrue(prompt.contains(#"{"found": false}"#))

        XCTAssertNil(CloudGrounder.parseCoordinates(from: #"{"found": false}"#))
        XCTAssertNil(CloudGrounder.parseCoordinates(from: #"{"found": false, "x": 629, "y": 1110}"#))
        XCTAssertEqual(CloudGrounder.parseCoordinates(from: #"{"x": 420, "y": 310}"#), CGPoint(x: 420, y: 310))
    }

    @MainActor
    func testAgentSessionHardBlocksDockClickWithoutPostingMouseEventsAndAllowsSystemChrome() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-dockguard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            directory: tmpDir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true
        )
        let transport = MockSessionTransport()
        let clickRecorder = ClickRecorder()
        let frame = makeSyntheticFrame()

        let session = AgentSession(
            state: AppState(),
            realtime: transport,
            telemetry: telemetry,
            captureFrameHook: { _ in frame },
            dockCheckHook: { pt in pt.y >= 1070 },
            clickActionHook: { pt, button, count, _ in
                await clickRecorder.record(point: pt, button: button, count: count)
            },
            groundElementHook: { _, _, _, _, _, _, _, _, _ in
                // Simulated VLM returning the bottom Dock Calendar icon coordinate (629, 1110)
                GroundedPoint(screenPoint: CGPoint(x: 629, y: 1110), bounds: nil, source: "cloud-vlm:gpt-5.4")
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 1361) },
            activeWindowHook: { _ in nil }
        )

        // 1. Non-Dock target landing inside Dock MUST be hard-blocked before posting any mouse event
        session.dispatchEventForTesting(.functionCall(
            callID: "call-dock-block",
            name: "click",
            argumentsJSON: #"{"target":"Calendar / 日历"}"#
        ))

        let deadline1 = Date().addingTimeInterval(3.0)
        while Date() < deadline1 {
            let outputs = await transport.toolOutputs
            if outputs.count >= 1 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterBlock = await clickRecorder.total()
        XCTAssertEqual(clicksAfterBlock, 0, "Hard guard MUST abort before dispatching any real mouse click")

        let outputs1 = await transport.toolOutputs
        XCTAssertEqual(outputs1.count, 1)
        XCTAssertTrue(outputs1[0].hasJPEG, "Blocked dock click must still attach current screenshot frame")
        let blockedPayload = decodeJSONDict(outputs1[0].outputJSON)
        XCTAssertEqual(blockedPayload?["ok"] as? Bool, false)
        XCTAssertEqual(blockedPayload?["blocked_dock_click"] as? Bool, true)
        XCTAssertEqual(blockedPayload?["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(blockedPayload?["active_window_visible"] as? Bool, false)
        XCTAssertTrue((blockedPayload?["error"] as? String ?? "").contains("Dock"))

        // 2. Explicit Dock target MUST be allowed through
        session.dispatchEventForTesting(.functionCall(
            callID: "call-dock-explicit",
            name: "click",
            argumentsJSON: #"{"target":"macOS Dock Calendar 图标"}"#
        ))

        let deadline2 = Date().addingTimeInterval(3.0)
        while Date() < deadline2 {
            let outputs = await transport.toolOutputs
            if outputs.count >= 2 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterAllowed = await clickRecorder.total()
        XCTAssertEqual(clicksAfterAllowed, 1, "Explicit system-chrome Dock target must be allowed to click")
        let outputs2 = await transport.toolOutputs
        XCTAssertEqual(outputs2.count, 2)
        let allowedPayload = decodeJSONDict(outputs2[1].outputJSON)
        XCTAssertEqual(allowedPayload?["ok"] as? Bool, true)
        XCTAssertNil(allowedPayload?["blocked_dock_click"])
    }

    // MARK: Fix 3 — Full diagnostic telemetry, screenshot persistence, privacy redaction, & pruning

    func testTelemetryLoggerRichFieldsScreenshotsPrivacyAndXCTestDefaultOff() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-telemetry-rich-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Default under XCTest must disable screenshot saving so tests never pollute ~/Library/Logs
        let defaultLogger = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        XCTAssertFalse(defaultLogger.saveScreenshots)
        XCTAssertNil(defaultLogger.saveScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]), step: 1, action: "click", stage: "post"))

        // Full diagnostic mode (keepText: true, saveScreenshotsOverride: true)
        let fullDir = tmpDir.appendingPathComponent("full")
        let fullLogger = TelemetryLogger(
            directory: fullDir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true
        )
        XCTAssertTrue(fullLogger.saveScreenshots)
        fullLogger.newTurn(source: "voice", prompt: "查看 Teams 周四日程", frontmostApp: "Microsoft Teams")

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])
        let groundShot = fullLogger.saveScreenshot(fakeJPEG, step: 2, action: "ground")
        let postShot = fullLogger.saveScreenshot(fakeJPEG, step: 2, action: "click", stage: "post")
        XCTAssertNotNil(groundShot)
        XCTAssertNotNil(postShot)
        XCTAssertTrue(groundShot!.hasSuffix("/turn01-step02-ground.jpg"))
        XCTAssertTrue(postShot!.hasSuffix("/turn01-step02-click-post.jpg"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fullDir.appendingPathComponent(groundShot!).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fullDir.appendingPathComponent(postShot!).path))

        fullLogger.logGrounding(
            target: "Calendar / 日历",
            source: "cloud-vlm:gpt-5.4",
            ms: 812.4,
            ok: true,
            x: 393,
            y: 694,
            screenX: 629,
            screenY: 1110,
            activeWindow: nil,
            activeWindowKnown: true,
            inDock: true,
            screenshot: groundShot
        )

        fullLogger.logToolCall(
            name: "click",
            ms: 840.2,
            ok: false,
            source: "cloud-vlm:gpt-5.4",
            x: 629,
            y: 1110,
            screenChanged: false,
            frontmostApp: "Microsoft Teams",
            target: "Calendar / 日历",
            error: "blocked in Dock",
            args: [
                "target": "Calendar / 日历",
                "button": "left",
                "count": 1,
                "name": "Microsoft Teams"
            ],
            result: [
                "ok": false,
                "blocked_dock_click": true,
                "visible_window_count": 0,
                "target_app_frontmost": false,
                "window_on_other_display": false,
                "warning": "No visible window",
                "error": "blocked in Dock",
                "windows": ["w1", "w2", "w3", "w4", "w5", "w6", "w7", "w8", "w9", "w10"]
            ],
            activeWindow: nil,
            activeWindowKnown: true,
            screenBounds: CGRect(x: 0, y: 0, width: 2048, height: 1152),
            visibleBounds: CGRect(x: 0, y: 33, width: 2048, height: 1037),
            screenshot: postShot
        )

        let fullLogURL = try XCTUnwrap(fullLogger.fileURL)
        let fullLines = try String(contentsOf: fullLogURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { decodeJSONDict(String($0)) }

        let groundEvt = try XCTUnwrap(fullLines.first(where: { $0["name"] as? String == "ground" }))
        XCTAssertEqual(groundEvt["x"] as? Int, 393)
        XCTAssertEqual(groundEvt["y"] as? Int, 694)
        XCTAssertEqual(groundEvt["screen_x"] as? Int, 629)
        XCTAssertEqual(groundEvt["screen_y"] as? Int, 1110)
        XCTAssertEqual(groundEvt["active_window_visible"] as? Bool, false)
        XCTAssertEqual(groundEvt["in_dock"] as? Bool, true)
        XCTAssertEqual(groundEvt["screenshot"] as? String, groundShot)

        let actionEvt = try XCTUnwrap(fullLines.first(where: { $0["name"] as? String == "action.exec" }))
        XCTAssertEqual(actionEvt["active_window_visible"] as? Bool, false)
        XCTAssertEqual(actionEvt["screen_bounds"] as? [Int], [0, 0, 2048, 1152])
        XCTAssertEqual(actionEvt["screen_visible_bounds"] as? [Int], [0, 33, 2048, 1037])
        let dockInsets = actionEvt["dock_insets"] as? [String: Int]
        XCTAssertEqual(dockInsets?["top"], 33)
        XCTAssertEqual(dockInsets?["bottom"], 82)
        XCTAssertEqual(actionEvt["screenshot"] as? String, postShot)

        let loggedArgs = actionEvt["args"] as? [String: Any]
        XCTAssertEqual(loggedArgs?["target"] as? String, "Calendar / 日历")
        XCTAssertEqual(loggedArgs?["button"] as? String, "left")
        XCTAssertEqual(loggedArgs?["count"] as? Int, 1)

        let loggedResult = actionEvt["result"] as? [String: Any]
        XCTAssertEqual(loggedResult?["blocked_dock_click"] as? Bool, true)
        XCTAssertEqual(loggedResult?["visible_window_count"] as? Int, 0)
        XCTAssertEqual(loggedResult?["target_app_frontmost"] as? Bool, false)
        XCTAssertEqual((loggedResult?["windows"] as? [String])?.count, 8, "Should cap windows preview to 8 entries")

        // Privacy mode (keepText: false) must redact free-text fields in args/result while keeping control metadata
        let privDir = tmpDir.appendingPathComponent("priv")
        let privLogger = TelemetryLogger(
            directory: privDir,
            enabledOverride: true,
            keepTextOverride: false,
            saveScreenshotsOverride: false
        )
        privLogger.logToolCall(
            name: "type_text",
            ms: 25.0,
            ok: true,
            target: "SuperSecretTarget",
            args: [
                "text": "my-secret-password-123",
                "target": "SuperSecretTarget",
                "action": "focus",
                "button": "left",
                "count": 2,
                "scan": "viewport"
            ],
            result: [
                "ok": true,
                "message": "typed confidential text",
                "visible_window_count": 1,
                "target_app_frontmost": true
            ],
            activeWindow: CGRect(x: 40, y: 60, width: 1200, height: 800),
            activeWindowKnown: true
        )

        let privLogURL = try XCTUnwrap(privLogger.fileURL)
        let privLines = try String(contentsOf: privLogURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { decodeJSONDict(String($0)) }
        let privAction = try XCTUnwrap(privLines.first(where: { $0["name"] as? String == "action.exec" }))
        XCTAssertEqual(privAction["active_window"] as? [Int], [40, 60, 1200, 800])
        XCTAssertEqual(privAction["active_window_visible"] as? Bool, true)
        XCTAssertNil(privAction["target"], "Top-level target text must be omitted when keepText=false")

        let privArgs = privAction["args"] as? [String: Any]
        XCTAssertEqual(privArgs?["text"] as? String, "[redacted]")
        XCTAssertEqual(privArgs?["target"] as? String, "[redacted]")
        XCTAssertEqual(privArgs?["action"] as? String, "focus")
        XCTAssertEqual(privArgs?["button"] as? String, "left")
        XCTAssertEqual(privArgs?["count"] as? Int, 2)
        XCTAssertEqual(privArgs?["scan"] as? String, "viewport")

        let privResult = privAction["result"] as? [String: Any]
        XCTAssertEqual(privResult?["ok"] as? Bool, true)
        XCTAssertEqual(privResult?["visible_window_count"] as? Int, 1)
        XCTAssertEqual(privResult?["message"] as? String, "[redacted]")
    }

    func testTelemetryLoggerPrunesOldFrameDirectoriesKeepingMostRecentTwenty() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-prune-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let fm = FileManager.default
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // Pre-populate 25 historical `*-frames` directories with monotonically increasing mtimes
        for i in 1...25 {
            let name = String(format: "20261201-0000%02d-swift-old%02d-frames", i, i)
            let dir = tmpDir.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let mtime = baseDate.addingTimeInterval(Double(i * 60))
            try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: dir.path)
        }
        // Plus one unrelated directory that must never be deleted
        let unrelatedDir = tmpDir.appendingPathComponent("keep-me-unrelated")
        try fm.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)

        // Creating a new TelemetryLogger with saveScreenshots enabled triggers pruning (keeping 20 including current)
        let logger = TelemetryLogger(
            directory: tmpDir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true,
            maxFrameDirsToKeep: 20
        )
        _ = logger.saveScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]), step: 1, action: "click", stage: "post")

        let entries = try fm.contentsOfDirectory(atPath: tmpDir.path)
        let frameDirs = entries.filter { $0.hasSuffix("-frames") }

        XCTAssertEqual(frameDirs.count, 20, "Must retain at most 20 *-frames directories")
        let currentFramesName = try XCTUnwrap(logger.framesDirURL?.lastPathComponent)
        XCTAssertTrue(frameDirs.contains(currentFramesName), "Current session frames directory must be preserved")
        XCTAssertTrue(entries.contains("keep-me-unrelated"), "Unrelated directories must never be pruned")

        // Verify EnvConfig toggle for SKYDIVE_TELEMETRY_SCREENSHOTS
        XCTAssertTrue(EnvConfig(values: [:]).telemetrySaveScreenshots)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_TELEMETRY_SCREENSHOTS": "0"]).telemetrySaveScreenshots)

        // The 6 oldest directories (old01..old06) should have been pruned; newest old07..old25 (19 dirs) + current = 20
        for i in 1...6 {
            let oldName = String(format: "20261201-0000%02d-swift-old%02d-frames", i, i)
            XCTAssertFalse(frameDirs.contains(oldName), "Old directory \(oldName) should have been pruned")
        }
        for i in 7...25 {
            let keptName = String(format: "20261201-0000%02d-swift-old%02d-frames", i, i)
            XCTAssertTrue(frameDirs.contains(keptName), "Recent directory \(keptName) should be kept")
        }
    }
}
