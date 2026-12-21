import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Local test helpers

private actor MockSessionTransport: RealtimeTransport {
    struct UserTextRecord: Sendable {
        let text: String
        let hasJPEG: Bool
    }

    var isConnected = true
    var userTexts: [UserTextRecord] = []
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {}
    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(UserTextRecord(text: text, hasJPEG: attachedJPEG != nil))
        if triggerResponse { createResponseCount += 1 }
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

private func extractWireJSON(from message: String) -> String? {
    for line in message.split(separator: "\n", omittingEmptySubsequences: true) {
        if let arrow = line.range(of: " -> ") {
            return String(line[arrow.upperBound...])
        }
    }
    return nil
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
        XCTAssertTrue(warnA.contains("open_app"), "Must instruct model to retry open_app or notify user")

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

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Teams\"\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let texts = await transport.userTexts
            if !texts.isEmpty && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.userTexts
        XCTAssertEqual(outputs.count, 1)
        let jsonStr = try XCTUnwrap(extractWireJSON(from: outputs[0].text))
        let payload = decodeJSONDict(jsonStr)
        XCTAssertEqual(payload?["ok"] as? Bool, true)
        XCTAssertEqual(payload?["frontmost_app"] as? String, "日历")
        XCTAssertEqual(payload?["target_app_frontmost"] as? Bool, false)
        XCTAssertEqual(payload?["visible_window_count"] as? Int, 0)
        XCTAssertEqual(payload?["window_on_other_display"] as? Bool, false)
        XCTAssertTrue((payload?["warning"] as? String ?? "").contains("Dock"))
    }

    // MARK: Fix 2 — System Dock coordinate guard & AgentSession click hard-block

    func testIsPointInSystemDockCoversBottomLeftRightMenuBarWindowAndMultiDisplay() {
        // 1. Bottom Dock (reproduces live incident: 2048x1152 display, AppKit visibleFrame.minY = 82, top menu bar = 33)
        let mainFrame = CGRect(x: 0, y: 0, width: 2048, height: 1152)
        let bottomDockVisible = CGRect(x: 0, y: 82, width: 2048, height: 1037)
        // Exact incident click point (629, 1110) must be classified as Dock
        XCTAssertTrue(ActionGate.isPointInSystemDock(
            CGPoint(x: 629, y: 1110),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Exact boundary y = 1152 - 82 = 1070 -> Dock; y = 1069 -> normal window
        XCTAssertTrue(ActionGate.isPointInSystemDock(
            CGPoint(x: 629, y: 1070),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 629, y: 1069),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Normal window interior -> false
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 629, y: 500),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))
        // Top macOS menu bar (y < 33) -> NOT Dock
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 629, y: 12),
            screenFrame: mainFrame,
            visibleFrame: bottomDockVisible
        ))

        // 2. Left Dock (76pt wide on left, 25pt menu bar at top)
        let fullHD = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftDockVisible = CGRect(x: 76, y: 0, width: 1844, height: 1055)
        XCTAssertTrue(ActionGate.isPointInSystemDock(
            CGPoint(x: 32, y: 540),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 80, y: 540),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 32, y: 10),
            screenFrame: fullHD,
            visibleFrame: leftDockVisible
        ))

        // 3. Right Dock (76pt wide on right, 25pt menu bar at top)
        let rightDockVisible = CGRect(x: 0, y: 0, width: 1844, height: 1055)
        XCTAssertTrue(ActionGate.isPointInSystemDock(
            CGPoint(x: 1890, y: 540),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 1840, y: 540),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))
        XCTAssertFalse(ActionGate.isPointInSystemDock(
            CGPoint(x: 1890, y: 10),
            screenFrame: fullHD,
            visibleFrame: rightDockVisible
        ))

        // 4. Multi-display: primary has no bottom Dock; secondary to the right has 80pt bottom Dock
        let screens = [
            ActionGate.ScreenMetrics(
                frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
                visibleFrame: CGRect(x: 0, y: 0, width: 2048, height: 1119)
            ),
            ActionGate.ScreenMetrics(
                frame: CGRect(x: 2048, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 2048, y: 80, width: 1920, height: 975)
            ),
        ]
        // Primary bottom edge has no Dock
        XCTAssertFalse(ActionGate.isPointInSystemDock(CGPoint(x: 600, y: 1120), screens: screens))
        // Secondary CG Y spans [72, 1152]; its 80pt bottom Dock spans [1072, 1152]
        XCTAssertTrue(ActionGate.isPointInSystemDock(CGPoint(x: 2500, y: 1120), screens: screens))
        XCTAssertFalse(ActionGate.isPointInSystemDock(CGPoint(x: 2500, y: 600), screens: screens))

        // 5. System-chrome allow-through predicate
        XCTAssertFalse(ActionGate.targetsSystemChrome("Calendar / 日历"))
        XCTAssertTrue(ActionGate.targetsSystemChrome("macOS Dock 中的日历图标"))
        XCTAssertTrue(ActionGate.targetsSystemChrome("程序坞上的 Safari"))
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
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 1361) },
            activeWindowHook: { _ in nil }
        )

        // 1. Non-Dock target landing inside Dock MUST be hard-blocked before posting any mouse event
        // On 2048x1152 screen with 1280x720 image, image (393, 694) -> screen (629, 1110)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 393 694 label=\"Calendar / 日历\"\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline1 = Date().addingTimeInterval(3.0)
        while Date() < deadline1 {
            let texts = await transport.userTexts
            if texts.count >= 1 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterBlock = await clickRecorder.total()
        XCTAssertEqual(clicksAfterBlock, 0, "Hard guard MUST abort before dispatching any real mouse click")

        let outputs1 = await transport.userTexts
        XCTAssertEqual(outputs1.count, 1)
        XCTAssertTrue(outputs1[0].hasJPEG, "Blocked dock click must still attach current screenshot frame")
        let blockedJSON = try XCTUnwrap(extractWireJSON(from: outputs1[0].text))
        let blockedPayload = decodeJSONDict(blockedJSON)
        XCTAssertEqual(blockedPayload?["ok"] as? Bool, false)
        XCTAssertEqual(blockedPayload?["blocked_dock_click"] as? Bool, true)
        XCTAssertEqual(blockedPayload?["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(blockedPayload?["active_window_visible"] as? Bool, false)
        XCTAssertTrue((blockedPayload?["error"] as? String ?? "").contains("Dock"))

        // 2. Explicit Dock target MUST be allowed through
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 393 694 label=\"macOS Dock Calendar 图标\"\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline2 = Date().addingTimeInterval(3.0)
        while Date() < deadline2 {
            let texts = await transport.userTexts
            if texts.count >= 2 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterAllowed = await clickRecorder.total()
        XCTAssertEqual(clicksAfterAllowed, 1, "Explicit system-chrome Dock target must be allowed to click")
        let outputs2 = await transport.userTexts
        XCTAssertEqual(outputs2.count, 2)
        let allowedJSON = try XCTUnwrap(extractWireJSON(from: outputs2[1].text))
        let allowedPayload = decodeJSONDict(allowedJSON)
        XCTAssertEqual(allowedPayload?["ok"] as? Bool, true)
        XCTAssertNil(allowedPayload?["blocked_dock_click"])
    }

    // MARK: Fix 3 — Compact async telemetry, screenshot persistence, & XCTest default off

    func testTelemetryLoggerScreenshotsAndXCTestDefaultOff() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-telemetry-rich-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Default under XCTest must disable screenshot saving so tests never pollute ~/Library/Application Support
        let defaultLogger = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        XCTAssertFalse(defaultLogger.saveScreenshots)
        XCTAssertNil(defaultLogger.saveScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]), step: 1, action: "click"))

        // Explicit screenshot persistence writes cleanly on serial ioQueue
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
        let postShot = try XCTUnwrap(fullLogger.saveScreenshot(fakeJPEG, step: 2, action: "click"))
        fullLogger.logToolCall(
            step: 2,
            tool: "click",
            ok: false,
            durationMs: 840.2,
            frontmostApp: "Microsoft Teams",
            screenChanged: false,
            screenshot: postShot.lastPathComponent,
            error: "blocked in Dock"
        )
        fullLogger.flush()

        XCTAssertTrue(FileManager.default.fileExists(atPath: postShot.path))
        let fullLogURL = try XCTUnwrap(fullLogger.fileURL)
        let fullLines = try String(contentsOf: fullLogURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { decodeJSONDict(String($0)) }
        let toolEvt = try XCTUnwrap(fullLines.first(where: { $0["name"] as? String == "tool.call" }))
        XCTAssertEqual(toolEvt["tool"] as? String, "click")
        XCTAssertEqual(toolEvt["screenshot"] as? String, postShot.lastPathComponent)

        XCTAssertTrue(EnvConfig(values: [:]).telemetrySaveScreenshots)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_TELEMETRY_SCREENSHOTS": "0"]).telemetrySaveScreenshots)
    }
}
