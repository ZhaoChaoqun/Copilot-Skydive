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

private actor ClickRecorder {
    var clicks: [(point: CGPoint, button: String, count: Int)] = []

    func record(point: CGPoint, button: String, count: Int) {
        clicks.append((point, button, count))
    }

    func total() -> Int { clicks.count }
}

private func decodeJSONDict(_ json: String) -> [String: Any]? {
    guard let data = json.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Tests for Fixes 1, 2, and 3

final class AppFocusDockGuardTelemetryTests: XCTestCase {

    // MARK: Fix 1 — Secure Input Guard & End-to-End CommandExecutor Enforcement

    func testSecureInputFocusBlocksKeyboardInjectionWhenSecureInputActive() async throws {
        XCTAssertNoThrow(try SecureInputFocus.ensureKeyboardInjectionAllowed(checkSecureInput: { false }))
        XCTAssertThrowsError(try SecureInputFocus.ensureKeyboardInjectionAllowed(checkSecureInput: { true })) { err in
            XCTAssertEqual(err as? DesktopControlError, .secureInputActive)
        }

        // End-to-end verification through CommandExecutor for text, press, and hotkey
        var delegates = CommandExecutor.Delegates()
        delegates.checkSecureInput = { true }
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(symbolicHotkeysEnabled: true, postEvents: false),
            delegates: delegates
        )

        for cmd in [
            SkydiveAppEvent.Command(kind: .text, text: "secret"),
            SkydiveAppEvent.Command(kind: .press, keyToken: "return"),
            SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "spotlight")
        ] {
            do {
                _ = try await executor.execute(cmd)
                XCTFail("Expected secureInputActive error for \(cmd.kind.rawValue)")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .secureInputActive)
            }
        }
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

        // 5. System chrome keywords are descriptive only; they do not authorize clicks.
        XCTAssertFalse(ActionGate.targetsSystemChrome("Calendar / 日历"))
        XCTAssertTrue(ActionGate.targetsSystemChrome("macOS Dock 中的日历图标"))
        XCTAssertTrue(ActionGate.targetsSystemChrome("程序坞上的 Safari"))
    }

    func testDockGuardRequiresVisibleApplicationIconIncludingRevealedAutoHiddenDock() {
        let point = CGPoint(x: 629, y: 1110)
        let frame = CGRect(x: 600, y: 1080, width: 60, height: 60)
        let app = MockUIElement(role: "AXDockItem", subrole: "AXApplicationDockItem", frame: frame)
        func blocked(_ hit: MockUIElement?, strip: Bool = true, owner: String? = "com.apple.dock") -> Bool {
            ActionGate.shouldBlockDockClick(point, inDockStrip: strip, ownerBundleID: owner, hit: hit)
        }
        for strip in [true, false] {
            XCTAssertFalse(blocked(app, strip: strip))
            for subrole in ["AXTrashDockItem", "AXFolderDockItem", "AXSeparatorDockItem", "AXSpacerDockItem",
                            "AXMinimizedWindowDockItem", "AXDocumentDockItem"] {
                XCTAssertTrue(blocked(MockUIElement(role: "AXDockItem", subrole: subrole, frame: frame), strip: strip), subrole)
            }
            XCTAssertTrue(blocked(MockUIElement(role: "AXList", frame: frame), strip: strip))
            XCTAssertTrue(blocked(MockUIElement(role: "AXDockItem", subrole: app.subrole, frame: .zero), strip: strip))
            XCTAssertTrue(blocked(MockUIElement(role: "AXDockItem", subrole: app.subrole, frame: frame.offsetBy(dx: 80, dy: 0)), strip: strip))
        }
        XCTAssertTrue(blocked(app, owner: "com.example.other"))
        XCTAssertTrue(blocked(nil, owner: nil))
        XCTAssertFalse(blocked(nil, strip: false, owner: nil))
    }

    @MainActor
    func testDesktopSessionBlocksTrashBeforeDispatchAndAllowsVisibleDockAppAndNormalClick() async throws {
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
        let frame = makeSharedSyntheticFrame()
        let trash = MockUIElement(role: "AXDockItem", subrole: "AXTrashDockItem",
                                  frame: CGRect(x: 600, y: 1080, width: 60, height: 60))
        let app = MockUIElement(role: "AXDockItem", subrole: "AXApplicationDockItem",
                                frame: CGRect(x: 770, y: 1080, width: 60, height: 60))

        let session = DesktopSession(
            state: AppState(),
            realtime: transport,
            telemetry: telemetry,
            captureFrameHook: { _ in frame },
            dockCheckHook: { pt in
                let hit = [trash, app].first { $0.frame?.contains(pt) == true }
                return ActionGate.shouldBlockDockClick(pt, inDockStrip: pt.y >= 1070,
                                                       ownerBundleID: hit == nil ? nil : "com.apple.dock", hit: hit)
            },
            clickActionHook: { pt, button, count, _ in
                await clickRecorder.record(point: pt, button: button, count: count)
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 1361) },
            activeWindowHook: { _ in nil }
        )

        // 1. The Trash icon must be blocked before posting any mouse click.
        // On 2048x1152 screen with 1280x720 image, image (393, 694) -> screen (629, 1110)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 393,694\nclick\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline1 = Date().addingTimeInterval(3.0)
        while Date() < deadline1 {
            let texts = await transport.userTexts
            if texts.count >= 1 && !session.isCommandRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterBlock = await clickRecorder.total()
        XCTAssertEqual(clicksAfterBlock, 0, "Hard guard MUST abort before dispatching any real mouse click")

        let outputs1 = await transport.userTexts
        XCTAssertEqual(outputs1.count, 1)
        XCTAssertTrue(outputs1[0].hasJPEG, "Blocked dock click must still attach current screenshot frame")
        XCTAssertTrue(outputs1[0].text.contains("Dock"), "Expected Dock block reason in: \(outputs1[0].text)")

        // 2. Both a normal click and a visible application icon in the same strip must work.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 393,300\nclick\nmove 500,694\nclick\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline2 = Date().addingTimeInterval(3.0)
        while Date() < deadline2 {
            let texts = await transport.userTexts
            if texts.count >= 2 && !session.isCommandRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicksAfterAllowed = await clickRecorder.clicks
        XCTAssertEqual(clicksAfterAllowed.count, 2)
        let appClick = try XCTUnwrap(clicksAfterAllowed.last?.point)
        XCTAssertTrue(try XCTUnwrap(app.frame).contains(appClick))
        let outputs2 = await transport.userTexts
        XCTAssertEqual(outputs2.count, 2)
        XCTAssertFalse(outputs2[1].text.contains("Dock"))
        XCTAssertTrue(outputs2[1].text.contains("Confirmed commands"))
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
