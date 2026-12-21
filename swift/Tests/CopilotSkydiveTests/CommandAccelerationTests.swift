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

private func extractFirstWireJSON(from wireResultsText: String) -> String? {
    for line in wireResultsText.split(separator: "\n", omittingEmptySubsequences: true) {
        if let arrow = line.range(of: " -> ") {
            return String(line[arrow.upperBound...])
        }
    }
    return nil
}

@MainActor
private func runWireInspectUI(
    on session: AgentSession,
    transport: AccelMockTransport,
    wireLine: String,
    timeoutSeconds: TimeInterval = 4.0
) async throws -> String {
    let priorCount = await transport.sentUserTexts.count
    session.dispatchEventForTesting(.responseCreated)
    session.dispatchEventForTesting(.assistantTextDelta("\(wireLine)\n"))
    session.dispatchEventForTesting(.responseDone)

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        let texts = await transport.sentUserTexts
        if texts.count > priorCount && !session.isToolRunnerActive {
            if let json = extractFirstWireJSON(from: texts[texts.count - 1].text) {
                return json
            }
        }
        try await Task.sleep(nanoseconds: 15_000_000)
    }
    XCTFail("Timed out waiting for wire command \(wireLine)")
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
        super.tearDown()
    }

    // MARK: 1. Legacy & AX-Tree Tools Purged (Pure-Vision Architecture)

    func testLegacyAndAXTreeToolsPurged() {
        let supported = SkydiveWire.supportedToolNames

        XCTAssertFalse(supported.contains("run_actions"))
        XCTAssertFalse(supported.contains("menu_action"))
        XCTAssertFalse(supported.contains("manage_windows"))
        XCTAssertFalse(supported.contains("read_text"))
        XCTAssertFalse(supported.contains("inspect_ui"))

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertFalse(prompt.contains("inspect_ui"))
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

        XCTAssertEqual(AgentSession.fastPostActionSettleNs, 100_000_000)
        XCTAssertEqual(AgentSession.windowTransitionSettleNs, 280_000_000)
    }

    func testFastDragAndClipboardPasteTimingAndLightweightStringSwap() {
        // B10: drag 8 steps x 6ms = 48ms (down from 16 x 12ms + 25ms = 217ms)
        XCTAssertEqual(DesktopActions.dragStepCount, 8)
        XCTAssertEqual(DesktopActions.dragStepDelayUs, 6_000)
        let waypoints = DesktopActions.dragWaypoints(
            from: CGPoint(x: 100, y: 200),
            to: CGPoint(x: 500, y: 600)
        )
        XCTAssertEqual(waypoints.count, 8)
        XCTAssertEqual(waypoints[0].x, 150, accuracy: 0.001)
        XCTAssertEqual(waypoints[0].y, 250, accuracy: 0.001)
        XCTAssertEqual(waypoints[7].x, 500, accuracy: 0.001)
        XCTAssertEqual(waypoints[7].y, 600, accuracy: 0.001)

        // B10: clipboardPaste waits tightened to 35ms + 20ms
        XCTAssertEqual(DesktopActions.clipboardPasteSettleUs, 35_000)
        XCTAssertEqual(DesktopActions.clipboardRestoreGraceUs, 20_000)

        // Lightweight string swap + restore on isolated pasteboard (1 hop for save+write)
        let pb = DesktopActions.runOnMainSync {
            NSPasteboard(name: .init("skydive-b10-test-\(UUID().uuidString)"))
        }
        defer { DesktopActions.runOnMainSync { pb.releaseGlobally() } }

        DesktopActions.setClipboardString("prior-user-text", pasteboard: pb)
        let (saved, changeCount) = DesktopActions.swapClipboardString("pasted-payload", markTransient: true, pasteboard: pb)
        XCTAssertEqual(DesktopActions.readClipboardString(pasteboard: pb), "pasted-payload")
        DesktopActions.restorePasteboard(saved, ifChangeCountEquals: changeCount, pasteboard: pb)
        XCTAssertEqual(DesktopActions.readClipboardString(pasteboard: pb), "prior-user-text")
    }

    func testOpenAppFastPathSkipsOpenCommandWhenVisibleWindowExists() {
        let windows = [
            WindowEntry(
                appName: "Google Chrome",
                pid: 4242,
                title: "GitHub",
                frame: CGRect(x: 0, y: 25, width: 1280, height: 800),
                isFrontmost: false
            )
        ]

        // Running regular app WITH visible on-screen window -> <3ms directActivate (no `/usr/bin/open` spawn)
        XCTAssertTrue(DesktopActions.hasVisibleWindow(forPID: 4242, in: windows))
        XCTAssertEqual(
            DesktopActions.resolveOpenAppPath(runningPID: 4242, windows: windows),
            .directActivate
        )

        // Running regular app with NO visible window (e.g. Cmd+W closed all windows) -> reopenViaOpenCommand
        XCTAssertFalse(DesktopActions.hasVisibleWindow(forPID: 9999, in: windows))
        XCTAssertEqual(
            DesktopActions.resolveOpenAppPath(runningPID: 9999, windows: windows),
            .reopenViaOpenCommand
        )

        // App not currently running -> launchNewProcess
        XCTAssertEqual(
            DesktopActions.resolveOpenAppPath(runningPID: nil, windows: windows),
            .launchNewProcess
        )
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
}
