import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Helpers for FocusGuardAndSpotlightTests

private final class FocusGuardLockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        _value = value
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    @discardableResult
    func mutate<R>(_ block: (inout T) -> R) -> R {
        lock.withLock { block(&_value) }
    }
}

private actor FocusGuardMockTransport: RealtimeTransport {
    struct SentTurn: Sendable {
        let text: String
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    var isConnected = true
    var sentTurns: [SentTurn] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {}
    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTurns.append(SentTurn(
            text: text,
            attachedImages: attachedImages,
            triggerResponse: triggerResponse
        ))
    }

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let imgs = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        try await sendUserText(text, attachedImages: imgs, triggerResponse: triggerResponse)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

private func makeFocusGuardFrame(tagByte: UInt8 = 128) -> CapturedFrame {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: 32,
        height: 20,
        bitsPerComponent: 8,
        bytesPerRow: 32 * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let level = CGFloat(tagByte) / 255.0
    ctx.setFillColor(CGColor(red: level, green: level, blue: level, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
    let img = ctx.makeImage()!
    let geom = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: 0,
        originY: 0,
        screenWidth: 1440,
        screenHeight: 900,
        imageWidth: 1440,
        imageHeight: 900,
        backingScaleFactor: 2.0
    )
    return CapturedFrame(
        cgImage: img,
        jpegData: Data([0xFF, 0xD8, tagByte, 0xFF, 0xD9]),
        geometry: geom,
        thumbnail: [UInt8](repeating: tagByte, count: 640),
        capturedAt: CFAbsoluteTimeGetCurrent(),
        frameGeneration: 1
    )
}

private func makeFocusGuardThumbnail(base: UInt8 = 100, patchCol: Int? = nil, patchValue: UInt8 = 180) -> [UInt8] {
    var bytes = [UInt8](repeating: base, count: 32 * 20)
    if let col = patchCol {
        let x0 = (col % 8) * 4
        for y in 8..<12 {
            for x in x0..<(x0 + 4) {
                bytes[y * 32 + x] = patchValue
            }
        }
    }
    return bytes
}

private func readJSONLEvents(from logger: TelemetryLogger) throws -> [[String: Any]] {
    logger.flush()
    guard let url = logger.fileURL, FileManager.default.fileExists(atPath: url.path) else {
        return []
    }
    let content = try String(contentsOf: url, encoding: .utf8)
    return content
        .split(separator: "\n")
        .compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
}

@MainActor
private func waitForCondition(
    timeoutSeconds: TimeInterval = 3.0,
    condition: @escaping () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

@MainActor
private func assertEventually(
    _ message: String = "Condition timed out",
    timeoutSeconds: TimeInterval = 3.0,
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: @escaping () async -> Bool
) async {
    let ok = await waitForCondition(timeoutSeconds: timeoutSeconds, condition: condition)
    XCTAssertTrue(ok, message, file: file, line: line)
}

// MARK: - Spotlight fail-clean

extension FocusGuardAndSpotlightTests {
    @MainActor
    func testSpotlightColdLaunchDismissesOnlyItsLostWindowAndConfirmsExitBeforeContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = TelemetryLogger(directory: directory, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame()
        let visible = FocusGuardLockedBox(false)
        let pollsAfterDismiss = FocusGuardLockedBox<Int?>(nil)
        let session = DesktopSession(
            state: AppState(), config: EnvConfig(values: [:]), realtime: transport, telemetry: logger,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { _ in XCTFail("Lost Spotlight must not type"); return (false, nil) },
                pressKeysAction: { _, _ in XCTFail("No global Escape or Enter"); return false },
                postActionSleep: { _ in },
                symbolicShortcut: { _ in visible.value = true; return (true, "Opened Spotlight") }
            ),
            physicalMonitor: PhysicalInputMonitor()
        )
        session.spotlightWindowSnapshotProvider = {
            if let polls = pollsAfterDismiss.value {
                pollsAfterDismiss.value = polls + 1
                if polls == 0 { return nil } // WindowServer failure does not prove disappearance.
                if polls >= 2 { visible.value = false }
            }
            guard visible.value else { return .init() }
            var overlay = DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [7042])
            overlay.systemOwnerPID = 608
            return overlay
        }
        session.dismissSpotlightWindowForTesting = { target in
            XCTAssertNil(pollsAfterDismiss.value, "One targeted action only")
            XCTAssertEqual(target.windowID, 7042)
            XCTAssertEqual(target.ownerPID, 608)
            pollsAfterDismiss.value = 0
            return true
        }
        session.submitTextPrompt("Launch Chrome")
        await assertEventually { await transport.sentTurns.count == 1 }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\nsleep 250\ntext Chrome\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)
        await assertEventually { await transport.sentTurns.count == 2 }
        let event = try readJSONLEvents(from: logger).first { $0["name"] as? String == "spotlight.fail_clean" }
        XCTAssertEqual(event?["outcome"] as? String, "exit_confirmed")
        XCTAssertFalse(visible.value)
        XCTAssertNotNil(session.keyboardFocusLoss, "Dismissing an overlay cannot authorize input into Notes")
    }

    @MainActor
    func testSpotlightDismissalRejectsUnownedReusedReplacedAndRefocusedWindows() async {
        typealias Snapshot = DesktopSession.SpotlightWindowSnapshot
        var lost = Snapshot(campoOverlayWindowIDs: [7042])
        lost.systemOwnerPID = 608
        var focused = lost
        focused.queryFocus = .window(7042)
        let reading = FocusGuardLockedBox<Snapshot?>(lost)
        let session = DesktopSession(
            state: AppState(), config: EnvConfig(values: [:]), realtime: FocusGuardMockTransport(),
            environment: DesktopEnvironment(postActionSleep: { _ in }), physicalMonitor: PhysicalInputMonitor()
        )
        session.spotlightWindowSnapshotProvider = { reading.value }
        session.dismissSpotlightWindowForTesting = { _ in XCTFail("No proven target"); return false }
        let epoch = session.turnEpoch
        session.replyState.coldSpotlightLaunchAt = session.monotonicNowProvider()
        for baseline: Snapshot? in [nil, lost, focused] {
            let outcome = await session.verifySpotlightOverlayVisible(epoch: epoch, preHotkeySnapshot: baseline)
            XCTAssertNil(outcome.dismissalTarget)
            let cleaned = await session.failCleanSpotlight(epoch: epoch, verification: outcome)
            XCTAssertFalse(cleaned)
        }

        let outcome = await session.verifySpotlightOverlayVisible(epoch: epoch, preHotkeySnapshot: Snapshot())
        XCTAssertNotNil(outcome.dismissalTarget)
        var swapped = Snapshot(campoOverlayWindowIDs: [7043])
        swapped.systemOwnerPID = 608
        var differentPID = lost
        differentPID.systemOwnerPID = 609
        for current: Snapshot? in [nil, Snapshot(), swapped, differentPID, focused] {
            reading.value = current
            let cleaned = await session.failCleanSpotlight(epoch: epoch, verification: outcome)
            XCTAssertFalse(cleaned)
        }

        // An accepted dismissal with no reliable post-action observation is not a confirmed exit.
        reading.value = lost
        session.dismissSpotlightWindowForTesting = { _ in reading.value = nil; return true }
        let cleaned = await session.failCleanSpotlight(epoch: epoch, verification: outcome)
        XCTAssertFalse(cleaned)
        XCTAssertNil(reading.value)
    }
}

// MARK: - Comprehensive Negative-Control Tests for Issues #74 & #98

final class FocusGuardAndSpotlightTests: XCTestCase {

    @MainActor
    func testIncidentALostSpotlightCannotRetargetEditorAcrossResponses() async throws {
        let transport = FocusGuardMockTransport()
        let editor = AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 4411)
        let currentApp = FocusGuardLockedBox(editor)
        let effects = FocusGuardLockedBox<[String]>([])
        let captures = FocusGuardLockedBox<[Bool]>([])
        let launches = FocusGuardLockedBox(0)
        let queryReady = FocusGuardLockedBox(false)
        let session = DesktopSession(
            state: AppState(), config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport, telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { fresh in
                    let tag = captures.mutate { $0.append(fresh); return UInt8($0.count) }
                    return makeFocusGuardFrame(tagByte: tag)
                },
                frontmostAppProvider: { currentApp.value },
                clickAction: { _, _, _, _ in effects.mutate { $0.append("click") } },
                textAction: { text in effects.mutate { $0.append(text) }; return (true, nil) },
                pressKeysAction: { key, _ in effects.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { _ in
                    queryReady.value = launches.mutate { $0 += 1; return $0 == 4 }
                    return (true, "Spotlight")
                }
            ),
            maxBatchScreenshots: 5
        )
        session.spotlightWindowSnapshotProvider = {
            guard launches.value > 0 else { return .init() }
            return .init(campoOverlayWindowIDs: [queryReady.value ? 42 : 41], queryFocus: queryReady.value ? .window(42) : nil)
        }
        session.keyboardTargetGuardProbes = .init(
            observeTarget: {
                let ax: KeyboardAXFocusContext = queryReady.value
                    ? .init(axAvailable: true, focusedElementPID: 9942,
                            focusedElementBundleID: "com.apple.campo", focusedElementAppName: "Siri",
                            role: "AXTextField", isEditable: true)
                    : .init(axAvailable: true, focusedElementPID: editor.pid,
                            focusedElementBundleID: editor.bundleID, role: "AXTextArea", isEditable: true)
                return KeyboardTargetSnapshot(
                    process: .from(appIdentity: editor),
                    axContext: ax,
                    spotlightState: queryReady.value ? .queryReady : .actionOnly,
                    spotlightFocus: queryReady.value ? .window(42) : nil,
                    focusGeneration: 1
                )
            },
            focusGeneration: { 1 }, isProcessAlive: { $0.pid == editor.pid }, isSecureInputActive: { false }
        )
        session.submitTextPrompt("Open Chrome")
        await assertEventually { await transport.sentTurns.count == 1 }
        session.appSession.recordInspection(.init(
            timestampMonotonic: 0, summary: "old",
            snapshot: .init(appName: "StaleApp", bundleID: "", pid: 72, windowTitle: "private title")
        ))
        func respond(_ commands: String) async {
            let count = await transport.sentTurns.count
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(commands + "\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually(commands) { await transport.sentTurns.count == count + 1 }
        }
        await respond("hotkey spotlight\ntext Chrome\npress enter")
        let retry = await transport.sentTurns[1]
        XCTAssertGreaterThanOrEqual(captures.value.count, 3, "Must recapture after the pre-failure hotkey screenshot")
        XCTAssertEqual(captures.value.last, true)
        XCTAssertEqual(retry.attachedImages.map(\.jpegData), [makeFocusGuardFrame(tagByte: UInt8(captures.value.count)).jpegData])
        XCTAssertTrue(retry.text.contains("com.apple.Notes | AXTextArea"))
        XCTAssertFalse(retry.text.contains("StaleApp") || retry.text.contains("private title"))
        await respond("text Chrome\npress enter")
        XCTAssertEqual(effects.value, [], "Incident A: zero characters and zero submissions in the underlying editor")
        for unsafe in [#"{"command":"text","text":"Chrome\r\n"}"#, "press enter", "press return", "press cmd+v"] {
            await respond(unsafe)
            XCTAssertEqual(effects.value, [], unsafe)
        }
        await respond("press cmd+l\ntext Chrome")
        await respond("hotkey spotlight\ntext Chrome\npress enter") // Reopened but still unfocused.
        await respond("press enter")
        XCTAssertEqual(effects.value, ["cmd+l"])
        currentApp.value = AppIdentity(name: "Unknown", bundleID: "", pid: 0)
        await respond("click\ntext leaked\npress enter")
        currentApp.value = editor
        await respond("press return")
        XCTAssertEqual(effects.value, ["cmd+l", "click"], "An unverified click cannot release the guard")
        await respond("click\ntext intended\npress enter")
        XCTAssertEqual(effects.value, ["cmd+l", "click", "click", "intended", "enter"])
        await respond("hotkey spotlight\ntext Chrome\npress enter")
        XCTAssertNotNil(session.keyboardFocusLoss)
        await respond("hotkey spotlight\ntext Chrome\npress enter")
        XCTAssertEqual(effects.value.suffix(2), ["Chrome", "enter"])
    }

    @MainActor
    func testSplitCommitCannotFollowAnUnsubmittedQueryOrDraftIntoAnotherWindow() async {
        for spotlight in [true, false] {
            let transport = FocusGuardMockTransport()
            let overlay = FocusGuardLockedBox(false)
            let window = FocusGuardLockedBox<CGWindowID>(123)
            let typed = FocusGuardLockedBox<[String]>([])
            let session = DesktopSession(
                state: AppState(), config: EnvConfig(values: [:]), realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in makeFocusGuardFrame() },
                    frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "app.editor", pid: 8432) },
                    textAction: { text in
                        typed.mutate { $0.append(text) }
                        overlay.value = false
                        window.value = 456
                        return (true, nil)
                    },
                    pressKeysAction: { _, _ in XCTFail("Must not submit into the replacement window"); return false },
                    postActionSleep: { _ in },
                    symbolicShortcut: { _ in overlay.value = true; return (true, "Spotlight") }
                )
            )
            session.liveWindowIDProbeForTesting = { _ in window.value }
            session.spotlightWindowSnapshotProvider = {
                overlay.value ? .init(campoOverlayWindowIDs: [22], queryFocus: .window(22)) : .init()
            }
            session.submitTextPrompt("Type and submit")
            await assertEventually { await transport.sentTurns.count == 1 }
            let first = spotlight ? "hotkey spotlight\ntext query\n" : "text draft\n"
            for (i, batch) in [first, "press enter\n", "text retry\n"].enumerated() {
                session.dispatchEventForTesting(.responseCreated)
                session.dispatchEventForTesting(.assistantTextDelta(batch))
                session.dispatchEventForTesting(.responseDone)
                await assertEventually { await transport.sentTurns.count == i + 2 }
            }
            XCTAssertEqual(typed.value, [spotlight ? "query" : "draft"])
            XCTAssertEqual(session.keyboardFocusLoss?.delivery, .fullyDelivered)
        }
    }

    @MainActor
    func testQuitSealsBatchAgainstQueuedAndLateStreamCommandsUntilNewPicture() async {
        let transport = FocusGuardMockTransport()
        let effects = FocusGuardLockedBox<[String]>([])
        let session = DesktopSession(
            state: AppState(), config: EnvConfig(values: [:]), realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in makeFocusGuardFrame(tagByte: effects.value.isEmpty ? 1 : 2) },
                frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "app.editor", pid: 8432) },
                textAction: { text in effects.mutate { $0.append(text) }; return (true, nil) },
                pressKeysAction: { key, _ in effects.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { _ in XCTFail("Unexpected Spotlight toggle"); return (false, "Unexpected hotkey") }
            ), maxBatchScreenshots: 5
        )
        session.submitTextPrompt("Quit and then check the screen")
        await assertEventually { await transport.sentTurns.count == 1 }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+q\nhotkey spotlight\ntext leaked\n"))
        await assertEventually { !effects.value.isEmpty }
        session.dispatchEventForTesting(.assistantTextDelta("press enter\nstop\n"))
        session.dispatchEventForTesting(.responseDone)
        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(effects.value, ["cmd+q"])
        let next = await transport.sentTurns.last
        XCTAssertEqual(next?.attachedImages.map(\.jpegData), [makeFocusGuardFrame(tagByte: 2).jpegData])
    }

    // MARK: - Part 1 (Issue #74): 3-State FocusDisposition & ExternalAppTracker

    func testIsSelfAppIsNotExpandedAndFocusDispositionThreeStateTruthTable() {
        let tracker = ExternalAppTracker(ownPID: 9999, ownBundleID: "com.copilot.skydive")

        // Invariant: `isSelfApp` must NEVER be expanded to include macOS system overlays.
        let nonSelfApps: [AppIdentity] = [
            AppIdentity(name: "OSDUIHelper", bundleID: "com.apple.OSDUIHelper", pid: 601),
            AppIdentity(name: "NotificationCenter", bundleID: "com.apple.notificationcenterui", pid: 602),
            AppIdentity(name: "UserNotificationCenter", bundleID: "com.apple.UserNotificationCenter", pid: 603),
            AppIdentity(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 604),
            AppIdentity(name: "LocalAuthenticationRemoteService", bundleID: "com.apple.LocalAuthenticationRemoteService", pid: 605),
            AppIdentity(name: "ControlCenter", bundleID: "com.apple.controlcenter", pid: 606),
            AppIdentity(name: "Spotlight", bundleID: "com.apple.Spotlight", pid: 607),
            AppIdentity(name: "Siri", bundleID: "com.apple.campo", pid: 608),
            AppIdentity(name: "Siri", bundleID: "com.apple.Siri", pid: 609),
        ]
        for app in nonSelfApps {
            XCTAssertFalse(
                tracker.isSelfApp(pid: app.pid, bundleID: app.bundleID, name: app.name),
                "isSelfApp must not absorb \(app.bundleID)"
            )
        }

        // Confirmed non-interactive passive overlays with unchanged original AX window -> .passiveOverlay
        let confirmedPassiveEvidence = FocusOverlayEvidence(
            axAvailable: true,
            candidateIsInteractive: false,
            originalWindowUnchanged: true,
            contradictoryEvidence: false
        )
        for passive in nonSelfApps.prefix(3) {
            XCTAssertEqual(
                FocusDisposition.classify(candidate: passive, evidence: confirmedPassiveEvidence),
                .passiveOverlay,
                "\(passive.bundleID) with non-interactive AX + unchanged window must be .passiveOverlay"
            )
        }

        // Negative control: UserNotificationCenter hosting an interactive permission modal -> .interactiveOrSensitive
        let interactiveModalEvidence = FocusOverlayEvidence(
            axAvailable: true,
            candidateIsInteractive: true,
            originalWindowUnchanged: true
        )
        XCTAssertEqual(
            FocusDisposition.classify(candidate: nonSelfApps[2], evidence: interactiveModalEvidence),
            .interactiveOrSensitive
        )

        // Negative control: Passive overlay candidate when original app's AX focused window CHANGED -> .interactiveOrSensitive
        let windowChangedEvidence = FocusOverlayEvidence(
            axAvailable: true,
            candidateIsInteractive: false,
            originalWindowUnchanged: false
        )
        XCTAssertEqual(
            FocusDisposition.classify(candidate: nonSelfApps[0], evidence: windowChangedEvidence),
            .interactiveOrSensitive
        )

        // Negative control: AX unavailable, PID == 0, or contradictory evidence -> .unknown (fail-safe)
        XCTAssertEqual(
            FocusDisposition.classify(
                candidate: nonSelfApps[0],
                evidence: FocusOverlayEvidence(axAvailable: false)
            ),
            .unknown
        )
        XCTAssertEqual(
            FocusDisposition.classify(
                candidate: AppIdentity(name: "Unknown", bundleID: "", pid: 0),
                evidence: confirmedPassiveEvidence
            ),
            .unknown
        )
        XCTAssertEqual(
            FocusDisposition.classify(
                candidate: nonSelfApps[1],
                evidence: FocusOverlayEvidence(
                    axAvailable: true,
                    candidateIsInteractive: false,
                    originalWindowUnchanged: true,
                    contradictoryEvidence: true
                )
            ),
            .unknown
        )

        // Interactive / sensitive overlays MUST ALWAYS classify .interactiveOrSensitive even without AX!
        let axUnavailable = FocusOverlayEvidence(axAvailable: false)
        for sensitive in nonSelfApps.dropFirst(3) {
            XCTAssertEqual(
                FocusDisposition.classify(candidate: sensitive, evidence: axUnavailable),
                .interactiveOrSensitive,
                "\(sensitive.bundleID) must NEVER be ignored even if AX is unavailable"
            )
        }
    }

    func testExternalAppTrackerNeverOverwritesLastExternalOrReactivatesPassiveOverlays() {
        let tracker = ExternalAppTracker(ownPID: 9999, ownBundleID: "com.copilot.skydive")
        let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 1001)
        let safari = AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 1002)
        let osd = AppIdentity(name: "OSDUIHelper", bundleID: "com.apple.OSDUIHelper", pid: 601)
        let notifCenter = AppIdentity(name: "NotificationCenter", bundleID: "com.apple.notificationcenterui", pid: 602)
        let userNotif = AppIdentity(name: "UserNotificationCenter", bundleID: "com.apple.UserNotificationCenter", pid: 603)
        let securityAgent = AppIdentity(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 604)

        XCTAssertTrue(tracker.recordCandidate(pid: chrome.pid, name: chrome.name, bundleID: chrome.bundleID))
        XCTAssertEqual(tracker.lastExternalApp(), chrome)

        // None of the passive overlays or SecurityAgent may corrupt lastExternal.
        for overlay in [osd, notifCenter, userNotif, securityAgent] {
            XCTAssertFalse(
                tracker.recordCandidate(pid: overlay.pid, name: overlay.name, bundleID: overlay.bundleID),
                "\(overlay.bundleID) must never overwrite lastExternal"
            )
            XCTAssertEqual(tracker.lastExternalApp(), chrome)
        }

        // resolveTargetApp with confirmed .passiveOverlay resolves back to Chrome without overwriting lastExternal.
        let resolvedDuringPassive = tracker.resolveTargetApp(
            currentFrontmost: userNotif,
            windowFallback: [osd, safari],
            currentFrontmostDisposition: .passiveOverlay,
            isProcessAlive: { $0 == chrome.pid }
        )
        XCTAssertEqual(resolvedDuringPassive, chrome)
        XCTAssertEqual(tracker.lastExternalApp(), chrome)

        // resolveTargetApp with .interactiveOrSensitive SecurityAgent MUST surface SecurityAgent (not hide it!)
        // while keeping lastExternal pinned to Chrome.
        let resolvedDuringSecurity = tracker.resolveTargetApp(
            currentFrontmost: securityAgent,
            windowFallback: [osd, safari],
            currentFrontmostDisposition: .interactiveOrSensitive,
            isProcessAlive: { $0 == chrome.pid }
        )
        XCTAssertEqual(resolvedDuringSecurity, securityAgent)
        XCTAssertEqual(tracker.lastExternalApp(), chrome)

        // resolveReactivationTarget must NEVER return a passive overlay even when Chrome exits and
        // passive overlays sit at the top of the window fallback list.
        let reactivationWhenChromeAlive = tracker.resolveReactivationTarget(
            windowFallback: [osd, notifCenter, userNotif, safari],
            isProcessAlive: { $0 == chrome.pid || $0 == safari.pid || $0 == osd.pid }
        )
        XCTAssertEqual(reactivationWhenChromeAlive, chrome)

        let reactivationWhenChromeExited = tracker.resolveReactivationTarget(
            windowFallback: [osd, notifCenter, userNotif, securityAgent, safari],
            isProcessAlive: { $0 != chrome.pid }
        )
        XCTAssertEqual(reactivationWhenChromeExited, safari)
    }

    @MainActor
    func testRapidPressBurstPausesDuringPassiveOverlayFlickerAndCompletesWithoutPostingIntoOverlay() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-passive-burst-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame(tagByte: 150)

        let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 1001)
        let passiveOverlays: [AppIdentity] = [
            AppIdentity(name: "OSDUIHelper", bundleID: "com.apple.OSDUIHelper", pid: 601),
            AppIdentity(name: "NotificationCenter", bundleID: "com.apple.notificationcenterui", pid: 602),
            AppIdentity(name: "UserNotificationCenter", bundleID: "com.apple.UserNotificationCenter", pid: 603),
        ]

        for overlay in passiveOverlays {
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let keysPostedWhileOverlayActive = FocusGuardLockedBox<Int>(0)
            let overlayPollsRemaining = FocusGuardLockedBox<Int>(0)
            let thumbStep = FocusGuardLockedBox<Int>(0)
            let currentOverlayActive = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: {
                    currentOverlayActive.value ? overlay : chrome
                },
                pressKeysAction: { key, _ in
                    if currentOverlayActive.value {
                        keysPostedWhileOverlayActive.mutate { $0 += 1 }
                    }
                    pressedKeys.mutate { $0.append(key) }
                    // After step 3, flicker the passive overlay for 2 polls before Chrome resumes!
                    if pressedKeys.value.count == 3 {
                        currentOverlayActive.value = true
                        overlayPollsRemaining.value = 2
                    }
                    return true
                },
                postActionSleep: { _ in },
                streamThumbnail: {
                    let idx = thumbStep.mutate { v -> Int in v += 1; return v }
                    return makeFocusGuardThumbnail(base: 100, patchCol: idx, patchValue: idx % 2 == 0 ? 190 : 30)
                }
            )

            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.focusObservationProvider = { expectedPID, _ in
                if currentOverlayActive.value {
                    let remaining = overlayPollsRemaining.mutate { v -> Int in
                        let before = v
                        if v > 0 { v -= 1 }
                        return before
                    }
                    if remaining > 0 {
                        return ForegroundFocusObservation(
                            rawFrontmost: overlay,
                            disposition: .passiveOverlay,
                            evidence: FocusOverlayEvidence(
                                axAvailable: true,
                                candidateIsInteractive: false,
                                originalWindowUnchanged: true
                            ),
                            expectedAppWindowID: 501
                        )
                    } else {
                        currentOverlayActive.value = false
                    }
                }
                return ForegroundFocusObservation(
                    rawFrontmost: chrome,
                    disposition: .interactiveOrSensitive,
                    evidence: FocusOverlayEvidence(
                        axAvailable: true,
                        candidateIsInteractive: false,
                        originalWindowUnchanged: (expectedPID == nil || expectedPID == chrome.pid)
                    ),
                    expectedAppWindowID: 501
                )
            }

            let priorTurns = await transport.sentTurns.count
            session.submitTextPrompt("Play 2048 burst")
            let sentInitial = await waitForCondition { await transport.sentTurns.count == priorTurns + 1 }
            XCTAssertTrue(sentInitial)

            let keys = ["left", "down", "left", "down", "right", "down", "left", "up"]
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(keys.map { "press \($0)" }.joined(separator: "\n") + "\n"))
            session.dispatchEventForTesting(.responseDone)

            let sentContinuation = await waitForCondition { await transport.sentTurns.count == priorTurns + 2 }
            XCTAssertTrue(sentContinuation)
            XCTAssertEqual(
                pressedKeys.value,
                keys,
                "Passive \(overlay.bundleID) flicker must not spuriously abort 8-step 2048 burst"
            )
            XCTAssertEqual(
                keysPostedWhileOverlayActive.value,
                0,
                "Zero keys may be posted while \(overlay.bundleID) is flickering"
            )
        }
    }

    @MainActor
    func testRapidPressBurstImmediatelyAbortsOnSensitiveOverlaysAndFailsSafeOnUnconfirmedUnknown() async throws {
        let frame = makeFocusGuardFrame(tagByte: 150)
        let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 1001)

        // 1. Sensitive / interactive overlays MUST immediately abort active bursts after step 1.
        let sensitiveOverlays: [AppIdentity] = [
            AppIdentity(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 701),
            AppIdentity(name: "LocalAuthenticationRemoteService", bundleID: "com.apple.LocalAuthenticationRemoteService", pid: 702),
            AppIdentity(name: "Siri", bundleID: "com.apple.campo", pid: 703),
            AppIdentity(name: "ControlCenter", bundleID: "com.apple.controlcenter", pid: 704),
            AppIdentity(name: "UserNotificationCenter", bundleID: "com.apple.UserNotificationCenter", pid: 705),
        ]

        for sensitive in sensitiveOverlays {
            let transport = FocusGuardMockTransport()
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let switchedToSensitive = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { switchedToSensitive.value ? sensitive : chrome },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    if pressedKeys.value.count == 1 {
                        switchedToSensitive.value = true
                    }
                    return true
                },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            session.focusObservationProvider = { _, _ in
                if switchedToSensitive.value {
                    // For UserNotificationCenter, simulate interactive permission dialog (candidateIsInteractive = true).
                    let evidence = FocusOverlayEvidence(
                        axAvailable: true,
                        candidateIsInteractive: true,
                        originalWindowUnchanged: false
                    )
                    let disp = FocusDisposition.classify(candidate: sensitive, evidence: evidence)
                    return ForegroundFocusObservation(
                        rawFrontmost: sensitive,
                        disposition: disp,
                        evidence: evidence,
                        expectedAppWindowID: 501
                    )
                }
                return ForegroundFocusObservation(
                    rawFrontmost: chrome,
                    disposition: .interactiveOrSensitive,
                    expectedAppWindowID: 501
                )
            }

            session.submitTextPrompt("Run burst")
            await assertEventually { await transport.sentTurns.count == 1 }

            let burst = Array(repeating: "press left", count: 8).joined(separator: "\n") + "\n"
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(burst))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(
                pressedKeys.value.count,
                1,
                "Interactive/sensitive \(sensitive.bundleID) must immediately abort remaining burst steps"
            )
            let continuation = await transport.sentTurns[1]
            XCTAssertTrue(continuation.text.contains("Aborted remaining 7 queued press steps: foreground app changed"))
        }

        // 2. Unconfirmed `.unknown` focus (AX unavailable / PID 0) must pause/re-verify and fail-safe abort
        //    without posting keys if original focus is never confirmed.
        let transportUnknown = FocusGuardMockTransport()
        let pressedUnknown = FocusGuardLockedBox<[String]>([])
        let unknownActive = FocusGuardLockedBox<Bool>(false)
        let unknownEnv = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { unknownActive.value ? AppIdentity(name: "Unknown", bundleID: "", pid: 0) : chrome },
            pressKeysAction: { key, _ in
                XCTAssertFalse(unknownActive.value, "Must never post keys while focus disposition is .unknown")
                pressedUnknown.mutate { $0.append(key) }
                if pressedUnknown.value.count == 2 { unknownActive.value = true }
                return true
            },
            postActionSleep: { _ in }
        )
        let unknownSession = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transportUnknown,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: unknownEnv
        )
        unknownSession.transientOverlayReverifyTimeoutNs = 75_000_000
        unknownSession.focusObservationProvider = { _, _ in
            if unknownActive.value {
                return ForegroundFocusObservation(
                    rawFrontmost: AppIdentity(name: "OSDUIHelper", bundleID: "com.apple.OSDUIHelper", pid: 601),
                    disposition: .unknown,
                    evidence: FocusOverlayEvidence(axAvailable: false),
                    expectedAppWindowID: 501
                )
            }
            return ForegroundFocusObservation(
                rawFrontmost: chrome,
                disposition: .interactiveOrSensitive,
                expectedAppWindowID: 501
            )
        }
        unknownSession.submitTextPrompt("Run burst with unknown AX")
        await assertEventually { await transportUnknown.sentTurns.count == 1 }

        let burstUnknown = Array(repeating: "press right", count: 6).joined(separator: "\n") + "\n"
        unknownSession.dispatchEventForTesting(.responseCreated)
        unknownSession.dispatchEventForTesting(.assistantTextDelta(burstUnknown))
        unknownSession.dispatchEventForTesting(.responseDone)

        await assertEventually { await transportUnknown.sentTurns.count == 2 }
        XCTAssertEqual(pressedUnknown.value.count, 2, "Unconfirmed .unknown focus must fail-safe abort after bounded re-verify")
    }

    // MARK: - Part 2 (Issue #98): Spotlight .actionOnly Pill Rejection & Hot-Reuse QueryRevision

    @MainActor
    func testSpotlightActionOnlyAppIntentPillBlocksTrailingTextAndEmitsTelemetry() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-spotlight-actiononly-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame(tagByte: 180)
        let typedTexts = FocusGuardLockedBox<[String]>([])
        let pressedKeys = FocusGuardLockedBox<[String]>([])

        // Reproduce Issue #98 Defect B (Round 5):
        // Pre-hotkey Spotlight is closed; Cmd+Space reopens an unfinished blank App Intent pill
        // (com.apple.campo Layer 23 centered window [2042] visible, YET queryFocus == nil -> .actionOnly!).
        let snapshotCalls = FocusGuardLockedBox<Int>(0)
        let actionOnlyPill = DesktopSession.SpotlightWindowSnapshot(
            campoOverlayWindowIDs: [2042],
            queryFocus: nil
        )
        XCTAssertEqual(SpotlightInputPolicy.classify(actionOnlyPill), .actionOnly)
        XCTAssertEqual(SpotlightInputPolicy.classify(DesktopSession.SpotlightWindowSnapshot()), .closed)
        XCTAssertEqual(
            SpotlightInputPolicy.classify(
                DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [2042], queryFocus: .window(2042))
            ),
            .queryReady
        )

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in (true, "Triggered \(name)") }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        session.spotlightWindowSnapshotProvider = {
            let idx = snapshotCalls.mutate { v -> Int in v += 1; return v }
            return idx == 1 ? DesktopSession.SpotlightWindowSnapshot() : actionOnlyPill
        }

        session.submitTextPrompt("Open Google Chrome")
        await assertEventually { await transport.sentTurns.count == 1 }

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertTrue(typedTexts.value.isEmpty, "Trailing `text Google Chrome` must NEVER leak when Spotlight is .actionOnly")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Trailing `press enter` must NEVER execute after .actionOnly abort")

        let events = try readJSONLEvents(from: telemetry)
        let spotFail = events.first(where: { $0["name"] as? String == "spotlight.focus_verification_failed" })
        XCTAssertNotNil(spotFail, "Must emit spotlight.focus_verification_failed telemetry")
        XCTAssertEqual(spotFail?["spotlight_state"] as? String, SpotlightOverlayState.actionOnly.rawValue)
        XCTAssertEqual(spotFail?["delivery_state"] as? String, KeyboardDeliveryState.notStarted.rawValue)

        let guardBlocked = events.first(where: { $0["name"] as? String == "keyboard.target_guard_blocked" })
        XCTAssertNotNil(guardBlocked, "Must emit structured keyboard.target_guard_blocked telemetry")
        XCTAssertEqual(guardBlocked?["reason"] as? String, KeyboardTargetBlockReason.spotlightNotQueryReady.rawValue)
    }

    @MainActor
    func testSpotlightHotReuseQueryRevisionAbortsStaleEnterWaitsForRefreshAndAddsZeroDelayOnColdOpen() async throws {
        let frame = makeFocusGuardFrame(tagByte: 170)

        // --- Subcase 1: Hot reuse with STALE BetterDisplay result aborts `press enter` with `fully_delivered` ---
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-hotreuse-stale-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let pollSleeps = FocusGuardLockedBox<[UInt64]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    return true
                },
                postActionSleep: { ns in pollSleeps.mutate { $0.append(ns) } },
                symbolicShortcut: { _ in XCTFail("Hot reuse must not toggle Cmd+Space"); return (false, "unexpected") }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.spotlightHotReuseRefreshTimeoutNs = 150_000_000
            // Spotlight is already focused on "2048" with stale BetterDisplay top hit that NEVER refreshes!
            session.spotlightWindowSnapshotProvider = {
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [3001],
                    queryFocus: .window(3001),
                    queryText: actions.value.contains("text:Google Chrome") ? "Google Chrome" : "2048",
                    resultDigest: "BetterDisplay · Apple Display Preset"
                )
            }

            session.submitTextPrompt("Switch to Google Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(
                actions.value,
                ["press:cmd+a", "press:backspace", "text:Google Chrome"],
                "Stale hot-reuse Spotlight result must abort immediate `press enter`"
            )
            XCTAssertFalse(pollSleeps.value.isEmpty, "Hot reuse must perform bounded refresh polling before aborting")

            let events = try readJSONLEvents(from: telemetry)
            let commitBlock = events.first(where: {
                ($0["name"] as? String) == "keyboard.target_guard_blocked"
                    && ($0["gate"] as? String) == "commit"
            })
            XCTAssertEqual(commitBlock?["reason"] as? String, KeyboardTargetBlockReason.spotlightQueryStale.rawValue)
            XCTAssertEqual(commitBlock?["delivery_state"] as? String, KeyboardDeliveryState.fullyDelivered.rawValue)

            let continuation = await transport.sentTurns[1]
            XCTAssertTrue(continuation.text.contains("delivery_state=fully_delivered"))
            XCTAssertEqual(continuation.attachedImages.count, 1, "Must capture fresh screenshot on stale hot-reuse abort")
        }

        // --- Subcase 2: Hot reuse where result refreshes on poll 3 proceeds cleanly to `press enter` ---
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let postTextPolls = FocusGuardLockedBox<Int>(0)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { _ in XCTFail("Hot reuse must not toggle Cmd+Space"); return (false, "unexpected") }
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
                let typed = actions.value.contains("text:Google Chrome")
                let poll = typed ? postTextPolls.mutate { v -> Int in v += 1; return v } : 0
                let digest = (typed && poll >= 3)
                    ? "Google Chrome — Application"
                    : "BetterDisplay · Apple Display Preset"
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [3002],
                    queryFocus: .window(3002),
                    queryText: typed ? "Google Chrome" : "2048",
                    resultDigest: digest
                )
            }

            session.submitTextPrompt("Switch to Google Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(actions.value, ["press:cmd+a", "press:backspace", "text:Google Chrome", "press:enter"])
            XCTAssertGreaterThanOrEqual(postTextPolls.value, 3)
        }

        // --- Subcase 3: Cold-open Spotlight launch adds 0ms hot-reuse delay before `press enter` ---
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let sleepsAfterText = FocusGuardLockedBox<[UInt64]>([])
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    return true
                },
                postActionSleep: { ns in
                    if actions.value.contains("text:Google Chrome") && !actions.value.contains("press:enter") {
                        sleepsAfterText.mutate { $0.append(ns) }
                    }
                },
                symbolicShortcut: { name in
                    actions.mutate { $0.append("hotkey:\(name)") }
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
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
                spotlightOpen.value
                    ? DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [3003],
                        queryFocus: .window(3003),
                        queryText: "Google Chrome",
                        resultDigest: "Google Chrome — Application"
                    )
                    : DesktopSession.SpotlightWindowSnapshot()
            }

            session.submitTextPrompt("Open Google Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(actions.value, ["hotkey:spotlight", "text:Google Chrome", "press:enter"])
            // Only standard 30ms text->press inter-command pacing may run; ZERO 25ms hot-reuse poll sleeps!
            let hotReusePollSleeps = sleepsAfterText.value.filter { $0 == SpotlightInputPolicy.hotReusePollIntervalNs }
            XCTAssertTrue(hotReusePollSleeps.isEmpty, "Cold-open Spotlight must add 0ms hot-reuse polling delay")
        }
    }

    // MARK: - Part 2 (Issue #98): Generic KeyboardTargetGuard Gates 1, 2, and 3

    func testKeyboardTargetGuardGate1AllowsNonStandardElectronWebViewUnknownAndBlocksDriftComposerSecureInput() {
        let launchA = Date(timeIntervalSince1970: 1_700_000_000)
        let launchB = Date(timeIntervalSince1970: 1_700_001_000)
        let electronProcess = KeyboardProcessIdentity(
            pid: 2100,
            launchDate: launchA,
            bundleID: "com.microsoft.VSCode",
            appName: "Visual Studio Code"
        )
        let otherProcess = KeyboardProcessIdentity(
            pid: 2200,
            launchDate: launchA,
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack"
        )
        let expectedElectron = ExpectedKeyboardTarget.app(
            process: electronProcess,
            windowID: 8001,
            intent: .click
        )

        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: { KeyboardTargetSnapshot(process: electronProcess, windowID: 8001) },
            focusGeneration: { 1 },
            isProcessAlive: { $0.matchesProcess(electronProcess) },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        ))

        // 1. Non-standard Electron / WebView / Terminal AX roles -> `.unknown` (ALLOWED, zero false-positive blocks!)
        for role in ["AXWebArea", "AXGroup", "AXScrollArea", "AXUnknown", nil] {
            let obs = KeyboardTargetSnapshot(
                process: electronProcess,
                windowID: 8001,
                axContext: KeyboardAXFocusContext(
                    axAvailable: true,
                    focusedElementPID: electronProcess.pid,
                    role: role,
                    isEditable: nil
                ),
                focusGeneration: 1
            )
            let result = guardObj.preflight(expected: expectedElectron, observed: obs)
            XCTAssertEqual(result.stateName, "unknown", "Role \(role ?? "nil") must classify as .unknown")
            XCTAssertTrue(result.isAllowed, "Non-standard Electron/WebView/Terminal AX role \(role ?? "nil") must NOT be blocked")
        }

        // AX unavailable on matching target -> `.unknown` (ALLOWED)
        let axUnavailableObs = KeyboardTargetSnapshot(
            process: electronProcess,
            windowID: 8001,
            axContext: KeyboardAXFocusContext(axAvailable: false),
            focusGeneration: 1
        )
        let axUnavailableResult = guardObj.preflight(expected: expectedElectron, observed: axUnavailableObs)
        XCTAssertEqual(axUnavailableResult.stateName, "unknown")
        XCTAssertTrue(axUnavailableResult.isAllowed)

        // 2. Native editable field -> `.verified`
        let nativeEditableObs = KeyboardTargetSnapshot(
            process: electronProcess,
            windowID: 8001,
            axContext: KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: electronProcess.pid,
                role: "AXTextField",
                isEditable: true
            ),
            focusGeneration: 1
        )
        XCTAssertEqual(guardObj.preflight(expected: expectedElectron, observed: nativeEditableObs), .verified)

        // 3. Cross-app focus drift -> `.mismatch(.crossAppFocusDrift)` (hard-blocked!)
        let driftedObs = KeyboardTargetSnapshot(process: otherProcess, windowID: 9002, focusGeneration: 2)
        XCTAssertEqual(
            guardObj.preflight(expected: expectedElectron, observed: driftedObs),
            .mismatch(.crossAppFocusDrift)
        )

        // 4. PID reuse (same PID, different launchDate) -> `.mismatch(.processExitedOrReplaced)`
        let recycledPIDProcess = KeyboardProcessIdentity(
            pid: 2100,
            launchDate: launchB,
            bundleID: "com.microsoft.VSCode",
            appName: "Visual Studio Code"
        )
        let recycledExpected = ExpectedKeyboardTarget.app(process: recycledPIDProcess, windowID: 8001, intent: .click)
        XCTAssertEqual(
            guardObj.preflight(expected: recycledExpected, observed: nativeEditableObs),
            .mismatch(.processExitedOrReplaced)
        )

        // 5. Composer focused -> `.mismatch(.composerFocused)`
        let composerObs = KeyboardTargetSnapshot(
            process: electronProcess,
            windowID: 8001,
            isComposerFocused: true,
            focusGeneration: 1
        )
        XCTAssertEqual(
            guardObj.preflight(expected: expectedElectron, observed: composerObs),
            .mismatch(.composerFocused)
        )

        // 6. Secure Input active -> `.mismatch(.secureInputActive)`
        let secureObs = KeyboardTargetSnapshot(
            process: electronProcess,
            windowID: 8001,
            isSecureInputActive: true,
            focusGeneration: 1
        )
        XCTAssertEqual(
            guardObj.preflight(expected: expectedElectron, observed: secureObs),
            .mismatch(.secureInputActive)
        )
    }

    func testKeyboardTargetGuardGate2AbortsMultiChunkUnicodeTypingMidFlightWithPartiallyDeliveredAndZeroReplay() async throws {
        let launchDate = Date(timeIntervalSince1970: 1_700_000_000)
        let targetProcess = KeyboardProcessIdentity(
            pid: 3100,
            launchDate: launchDate,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome"
        )
        let expected = ExpectedKeyboardTarget.app(process: targetProcess, windowID: 777, intent: .click)

        let focusGen = FocusGuardLockedBox<UInt64>(10)
        let processAlive = FocusGuardLockedBox<Bool>(true)
        let postedChunks = FocusGuardLockedBox<[[UInt16]]>([])

        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: {
                KeyboardTargetSnapshot(
                    process: targetProcess,
                    windowID: 777,
                    focusGeneration: focusGen.value
                )
            },
            focusGeneration: { focusGen.value },
            isProcessAlive: { _ in processAlive.value },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        ))

        var delegates = CommandExecutor.Delegates()
        delegates.checkKeyboardInFlight = guardObj.makeInFlightChecker(
            expected: expected,
            baselineGeneration: 10
        )
        delegates.onUnicodeChunkPosted = { chunk in
            let count = postedChunks.mutate { arr -> Int in
                arr.append(chunk)
                return arr.count
            }
            // Simulate cross-app focus drift immediately after the 2nd UTF-16 chunk is delivered!
            if count == 2 {
                focusGen.value = 11
            }
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            delegates: delegates
        )

        // Multi-chunk Unicode payload (> short threshold so it produces >= 4 chunks).
        let longUnicode = "Hello Copilot Skydive 🚀 你好世界 — Multi-Chunk Unicode Typing Guard Verification 1234567890"
        let fullChunkCount = DesktopText.chunkUTF16(longUnicode, maxUnitsPerChunk: DesktopText.unicodeChunkSize).count
        XCTAssertGreaterThanOrEqual(fullChunkCount, 4, "Test fixture must exercise multiple UTF-16 chunks")

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: longUnicode))
            XCTFail("Expected mid-chunk focus drift to abort remaining chunks")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Expected keyboardTargetBlocked, got \(err)")
            }
            XCTAssertEqual(deliveryState, .partiallyDelivered)
            XCTAssertEqual(reason, .focusGenerationDrifted)
        }

        XCTAssertEqual(
            postedChunks.value.count,
            2,
            "Must abort immediately after chunk 2 with zero remaining chunks and zero blind replay"
        )
    }

    @MainActor
    func testDesktopSessionGate1AndGate3BlockCrossAppDriftAndAllowElectronUnknownEndToEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-kbguard-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame(tagByte: 140)

        let electronApp = AppIdentity(name: "Visual Studio Code", bundleID: "com.microsoft.VSCode", pid: 4101)
        let slackApp = AppIdentity(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 4202)
        let activeApp = FocusGuardLockedBox<AppIdentity>(electronApp)
        let focusGen = FocusGuardLockedBox<UInt64>(1)
        let typedTexts = FocusGuardLockedBox<[String]>([])
        let pressedKeys = FocusGuardLockedBox<[String]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { activeApp.value },
            clickAction: { _, _, _, _ in },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in }
        )

        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
            observeTarget: {
                let app = activeApp.value
                return KeyboardTargetSnapshot(
                    process: KeyboardProcessIdentity(pid: app.pid, bundleID: app.bundleID, appName: app.name),
                    windowID: app.pid == electronApp.pid ? 9101 : 9202,
                    axContext: KeyboardAXFocusContext(
                        axAvailable: true,
                        focusedElementPID: app.pid,
                        role: "AXWebArea",
                        isEditable: nil
                    ),
                    focusGeneration: focusGen.value
                )
            },
            focusGeneration: { focusGen.value },
            isProcessAlive: { $0.pid > 0 },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        )

        // 1. Electron AXWebArea (.unknown) with consistent target -> ALLOWED (click -> text -> press enter)
        session.submitTextPrompt("Type in Electron editor")
        await assertEventually { await transport.sentTurns.count == 1 }

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext Hello Electron\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(typedTexts.value, ["Hello Electron"], "Non-standard Electron AXWebArea (.unknown) must not be false-positive blocked")
        XCTAssertEqual(pressedKeys.value, ["enter"])

        // 2. Cross-app focus drift AFTER click (prior intent) and BEFORE text -> Gate 1 HARD BLOCKS!
        //    (Verifies `expected` is NEVER self-seeded at `text` time.)
        typedTexts.value = []
        pressedKeys.value = []
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\n"))
        // Wait for click to establish VS Code as expected target, then drift to Slack before text!
        session.dispatchEventForTesting(.responseDone)
        await assertEventually { await transport.sentTurns.count == 3 }

        activeApp.value = slackApp
        focusGen.value = 2
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text Secret Message\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 4 }
        XCTAssertTrue(typedTexts.value.isEmpty, "Gate 1 must hard-block cross-app drift before typing any character")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Coupled `press enter` must be aborted when Gate 1 blocks `text`")

        // 3. Gate 3 Commit: Focus drifts AFTER `text` completes cleanly and BEFORE `press enter` ->
        //    `text` delivered, `press enter` ABORTED with `delivery_state == "fully_delivered"`!
        activeApp.value = electronApp
        focusGen.value = 3
        let envGate3 = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { activeApp.value },
            clickAction: { _, _, _, _ in },
            textAction: { text in
                typedTexts.mutate { $0.append(text) }
                // Drift to Slack right after text finishes, before coupled `press enter`!
                activeApp.value = slackApp
                focusGen.value = 4
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in }
        )
        let sessionGate3 = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: envGate3
        )
        sessionGate3.keyboardTargetGuardProbes = session.keyboardTargetGuardProbes
        let countBeforeGate3 = await transport.sentTurns.count
        sessionGate3.submitTextPrompt("Type and submit")
        await assertEventually { await transport.sentTurns.count == countBeforeGate3 + 1 }

        sessionGate3.dispatchEventForTesting(.responseCreated)
        sessionGate3.dispatchEventForTesting(.assistantTextDelta("click\ntext Draft Text\npress enter\n"))
        sessionGate3.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == countBeforeGate3 + 2 }
        XCTAssertEqual(typedTexts.value, ["Draft Text"])
        XCTAssertTrue(pressedKeys.value.isEmpty, "Gate 3 must abort coupled `press enter` after post-text focus drift")

        let events = try readJSONLEvents(from: telemetry)
        let gate1Evt = events.first(where: {
            ($0["name"] as? String) == "keyboard.target_guard_blocked"
                && ($0["gate"] as? String) == "preflight"
                && ($0["reason"] as? String) == KeyboardTargetBlockReason.crossAppFocusDrift.rawValue
        })
        XCTAssertEqual(gate1Evt?["delivery_state"] as? String, KeyboardDeliveryState.notStarted.rawValue)

        let gate3Evt = events.first(where: {
            ($0["name"] as? String) == "keyboard.target_guard_blocked"
                && ($0["gate"] as? String) == "commit"
                && ($0["delivery_state"] as? String) == KeyboardDeliveryState.fullyDelivered.rawValue
        })
        XCTAssertNotNil(gate3Evt, "Gate 3 commit abort must emit structured telemetry with delivery_state=fully_delivered")
    }

    @MainActor
    func testDesktopSessionGate2MidChunkDriftThroughRealCommandExecutorAbortsCoupledEnterAndEmitsPartiallyDelivered() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-gate2-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame(tagByte: 135)

        let chromeApp = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 5101)
        let focusGen = FocusGuardLockedBox<UInt64>(1)
        let postedChunks = FocusGuardLockedBox<Int>(0)
        let pressedKeys = FocusGuardLockedBox<[String]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { chromeApp },
            clickAction: { _, _, _, _ in },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        // Exercise the real `CommandExecutor.executeText` multi-chunk path without posting real OS events.
        var settings = session.commandExecutor.settings
        settings.postEvents = false
        session.commandExecutor.updateSettings(settings)
        session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
            let n = postedChunks.mutate { v -> Int in v += 1; return v }
            if n == 2 {
                // Simulate cross-app activation bumping focusGeneration after chunk 2!
                focusGen.value = 2
            }
        }
        session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
            observeTarget: {
                KeyboardTargetSnapshot(
                    process: KeyboardProcessIdentity(pid: chromeApp.pid, bundleID: chromeApp.bundleID, appName: chromeApp.name),
                    windowID: 8801,
                    focusGeneration: focusGen.value
                )
            },
            focusGeneration: { focusGen.value },
            isProcessAlive: { $0.pid == chromeApp.pid },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        )

        session.submitTextPrompt("Type multi-chunk text and submit")
        await assertEventually { await transport.sentTurns.count == 1 }

        let longText = "Hello Copilot Skydive 🚀 你好世界 Multi-Chunk Guard Verification 9876543210"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext \(longText)\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(postedChunks.value, 2, "Gate 2 must abort after chunk 2 with zero remaining chunks")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Coupled `press enter` must NOT fire after Gate 2 mid-chunk abort")

        let events = try readJSONLEvents(from: telemetry)
        let inFlightEvt = events.first(where: {
            ($0["name"] as? String) == "keyboard.target_guard_blocked"
                && ($0["gate"] as? String) == "in_flight"
        })
        XCTAssertEqual(inFlightEvt?["delivery_state"] as? String, KeyboardDeliveryState.partiallyDelivered.rawValue)
        XCTAssertEqual(inFlightEvt?["reason"] as? String, KeyboardTargetBlockReason.focusGenerationDrifted.rawValue)

        let continuation = await transport.sentTurns[1]
        XCTAssertTrue(continuation.text.contains("delivery_state=partially_delivered"))
        XCTAssertEqual(continuation.attachedImages.count, 1)
    }

    // MARK: - Round-1 Production-Wiring P1 Negative-Control Tests

    @MainActor
    func testProductionGate2WiringAbortsMidTypingWhenNonActivatingCampoDismissesWithUnchangedAppPID() async throws {
        // P1 #1: Do NOT inject `keyboardTargetGuardProbes` or `spotlightWindowSnapshotProvider`!
        // Exercise the REAL production `makeKeyboardTargetGuard()` Gate 2 spotlight closure.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-p1-campo-gate2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let frame = makeFocusGuardFrame(tagByte: 160)

        let underlyingApp = AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 6101)
        let campoVisible = FocusGuardLockedBox<Bool>(false)
        let postedChunks = FocusGuardLockedBox<Int>(0)
        let pressedKeys = FocusGuardLockedBox<[String]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { underlyingApp },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            },
            postActionSleep: { _ in },
            symbolicShortcut: { name in
                campoVisible.value = true
                return (true, "Triggered \(name)")
            }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        var settings = session.commandExecutor.settings
        settings.postEvents = false
        session.commandExecutor.updateSettings(settings)
        session.liveSpotlightSnapshotProbeForTesting = {
            campoVisible.value
                ? DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [7042], queryFocus: .window(7042))
                : DesktopSession.SpotlightWindowSnapshot()
        }
        session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
            let n = postedChunks.mutate { v -> Int in v += 1; return v }
            // Non-activating Campo disappears after chunk 2 while Notes PID & focusGeneration stay UNCHANGED!
            if n == 2 {
                campoVisible.value = false
            }
        }

        session.submitTextPrompt("Launch app via Spotlight")
        await assertEventually { await transport.sentTurns.count == 1 }

        let longQuery = "Google Chrome Browser Application Search Query 1234567890"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext \(longQuery)\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(postedChunks.value, 2, "Production Gate 2 must abort remaining chunks immediately when Campo dismisses")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Coupled `press enter` must not execute after Campo dismissed mid-typing")

        let events = try readJSONLEvents(from: telemetry)
        let blockEvt = events.first(where: {
            ($0["name"] as? String) == "keyboard.target_guard_blocked"
                && ($0["gate"] as? String) == "in_flight"
        })
        XCTAssertEqual(blockEvt?["reason"] as? String, KeyboardTargetBlockReason.spotlightNotQueryReady.rawValue)
        XCTAssertEqual(blockEvt?["delivery_state"] as? String, KeyboardDeliveryState.partiallyDelivered.rawValue)
    }

    @MainActor
    func testProductionGate2WiringAbortsOnSamePIDWindowSwitchAndModalSheet() async throws {
        // P1 #2: Real production `makeKeyboardTargetGuard()` (NO `keyboardTargetGuardProbes` bypass!)
        // must abort mid-typing when Browser Window A -> Window B OR a same-PID modal sheet pops,
        // even though PID and `focusGeneration` are unchanged!
        let frame = makeFocusGuardFrame(tagByte: 155)
        let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 6201)

        // Subcase A: Same-PID Window A (9001) -> Window B (9002)
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-p1-win-switch-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let currentWindowID = FocusGuardLockedBox<CGWindowID?>(9001)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { chrome },
                clickAction: { _, _, _, _ in },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in currentWindowID.value }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 {
                    currentWindowID.value = 9002 // Same PID, different window!
                }
            }

            session.submitTextPrompt("Type into Window A")
            await assertEventually { await transport.sentTurns.count == 1 }

            let payload = "Typing inside Browser Window A before Window B takes focus 1234567890"
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext \(payload)\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2, "Same-PID window switch must abort remaining chunks in Gate 2")
            XCTAssertTrue(pressedKeys.value.isEmpty)

            let events = try readJSONLEvents(from: telemetry)
            let evt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "in_flight" })
            XCTAssertEqual(evt?["reason"] as? String, KeyboardTargetBlockReason.windowChanged.rawValue)
            XCTAssertEqual(evt?["delivery_state"] as? String, KeyboardDeliveryState.partiallyDelivered.rawValue)
        }

        // Subcase B: Same-PID modal sheet pops while layer-0 CGWindowID stays 9001
        do {
            let transport = FocusGuardMockTransport()
            let sheetOpen = FocusGuardLockedBox<Bool>(false)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { chrome },
                clickAction: { _, _, _, _ in },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in 9001 }
            session.liveModalSheetProbeForTesting = { _ in sheetOpen.value }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 {
                    sheetOpen.value = true
                }
            }

            session.submitTextPrompt("Type before modal sheet")
            await assertEventually { await transport.sentTurns.count == 1 }

            let payload = "Typing inside document before Save As modal sheet pops 1234567890"
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext \(payload)\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2, "Same-PID modal sheet must abort remaining chunks in Gate 2")
            XCTAssertTrue(pressedKeys.value.isEmpty)
        }
    }

    @MainActor
    func testSpotlightHotReuseRefusesEnterWithoutPositiveRefreshEvidenceEvenAfter280msAndEnforcesWallClockDeadline() async throws {
        // P1 #3 & #7: No blind 280ms fallback! Static thumbnail + no AX resultDigest + no queryRevision
        // MUST fail closed even with timeout > 280ms (e.g. 400ms).
        let frame = makeFocusGuardFrame(tagByte: 165)
        let staticThumb = makeFocusGuardThumbnail(base: 95)

        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-p1-no-blind-280-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { text in actions.mutate { $0.append("text:\(text)") }; return (true, nil) },
                pressKeysAction: { key, _ in actions.mutate { $0.append("press:\(key)") }; return true },
                postActionSleep: { _ in },
                streamThumbnail: { staticThumb }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.spotlightHotReuseRefreshTimeoutNs = 400_000_000 // > 280ms!
            session.spotlightWindowSnapshotProvider = {
                // No AX resultDigest, no queryRevision, and static streamThumbnail -> zero positive refresh evidence!
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [4101],
                    queryFocus: .window(4101),
                    queryText: actions.value.contains("text:Google Chrome") ? "Google Chrome" : "2048"
                )
            }

            session.submitTextPrompt("Switch to Google Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(
                actions.value,
                ["press:cmd+a", "press:backspace", "text:Google Chrome"],
                "Hot-reuse without positive digest/revision/visual refresh must NEVER blindly submit Enter after >280ms"
            )
            let events = try readJSONLEvents(from: telemetry)
            let commitEvt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "commit" })
            XCTAssertEqual(commitEvt?["reason"] as? String, KeyboardTargetBlockReason.spotlightQueryStale.rawValue)
            XCTAssertEqual(commitEvt?["delivery_state"] as? String, KeyboardDeliveryState.fullyDelivered.rawValue)
        }

        // Positive control: real Spotlight result-region luma digest change confirms refresh and permits Enter!
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let refreshedThumb = makeFocusGuardThumbnail(base: 95, patchCol: 3, patchValue: 220)
            XCTAssertNotEqual(
                SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: staticThumb),
                SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: refreshedThumb)
            )
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
                textAction: { text in actions.mutate { $0.append("text:\(text)") }; return (true, nil) },
                pressKeysAction: { key, _ in actions.mutate { $0.append("press:\(key)") }; return true },
                postActionSleep: { _ in },
                streamThumbnail: { actions.value.contains("text:Google Chrome") ? refreshedThumb : staticThumb }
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
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [4102],
                    queryFocus: .window(4102),
                    queryText: actions.value.contains("text:Google Chrome") ? "Google Chrome" : "2048"
                )
            }
            session.submitTextPrompt("Switch to Google Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(actions.value, ["press:cmd+a", "press:backspace", "text:Google Chrome", "press:enter"])
        }

        // Wall-clock deadline check (P1 #7): slow probes advancing monotonic clock past 350ms stop early
        // rather than running all 14+ poll iterations.
        do {
            let transport = FocusGuardMockTransport()
            let nowBox = FocusGuardLockedBox<TimeInterval>(1000.0)
            let probeCalls = FocusGuardLockedBox<Int>(0)
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            session.monotonicNowProvider = { nowBox.value }
            session.spotlightHotReuseRefreshTimeoutNs = 350_000_000
            session.spotlightWindowSnapshotProvider = {
                probeCalls.mutate { $0 += 1 }
                // Simulate each live AX probe consuming 180ms of wall-clock time!
                nowBox.mutate { $0 += 0.180 }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [4103],
                    queryFocus: .window(4103),
                    queryText: "Google Chrome",
                    resultDigest: "BetterDisplay · Apple Display Preset"
                )
            }
            let hotReuse = SpotlightHotReuseState(
                revision: 1,
                queryFocus: .window(4103),
                preReuseQueryText: "2048",
                preReuseResultDigest: "BetterDisplay · Apple Display Preset",
                expectedQueryText: "Google Chrome"
            )
            let outcome = await session.waitForSpotlightHotReuseRefresh(hotReuse, epoch: session.turnEpoch)
            guard case .failed(let reason, _, _) = outcome else {
                return XCTFail("Expected stale failure at wall-clock deadline, got \(outcome)")
            }
            XCTAssertEqual(reason, .spotlightQueryStale)
            XCTAssertLessThanOrEqual(
                probeCalls.value,
                3,
                "Real wall-clock monotonic deadline must terminate after ~2 slow 180ms probes instead of running 14 iterations"
            )
        }
    }

    @MainActor
    func testEmbeddedNewlineInsideSpotlightTextRoutesReturnThroughGate3() async throws {
        // P1 #4: `text "Chrome\n"` targeting Spotlight hot reuse MUST split trailing `\n`
        // and pass Return through Gate 3 hot-reuse freshness verification!
        let frame = makeFocusGuardFrame(tagByte: 175)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-p1-embedded-nl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = FocusGuardMockTransport()
        let actions = FocusGuardLockedBox<[String]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 401) },
            textAction: { text in
                XCTAssertFalse(text.contains("\n"), "Embedded newline must be split out before posting text into Spotlight")
                actions.mutate { $0.append("text:\(text)") }
                return (true, nil)
            },
            pressKeysAction: { key, _ in
                actions.mutate { $0.append("press:\(key)") }
                return true
            },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: env
        )
        session.spotlightHotReuseRefreshTimeoutNs = 120_000_000
        // Stale BetterDisplay result never refreshes -> embedded `\n` Return MUST be blocked by Gate 3!
        session.spotlightWindowSnapshotProvider = {
            DesktopSession.SpotlightWindowSnapshot(
                campoOverlayWindowIDs: [5201],
                queryFocus: .window(5201),
                queryText: actions.value.contains("text:Chrome") ? "Chrome" : "2048",
                resultDigest: "BetterDisplay · Apple Display Preset"
            )
        }

        session.submitTextPrompt("Launch Chrome")
        await assertEventually { await transport.sentTurns.count == 1 }

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(
            "{\"command\":\"hotkey\",\"name\":\"spotlight\"}\n{\"command\":\"text\",\"text\":\"Chrome\\n\"}\n"
        ))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(
            actions.value,
            ["press:cmd+a", "press:backspace", "text:Chrome"],
            "Embedded `\\n` inside Spotlight `text \"Chrome\\n\"` must be gated and blocked when hot-reuse results are stale"
        )
        let events = try readJSONLEvents(from: telemetry)
        let commitBlock = events.first(where: {
            ($0["name"] as? String) == "keyboard.target_guard_blocked"
                && ($0["gate"] as? String) == "commit"
        })
        XCTAssertEqual(commitBlock?["reason"] as? String, KeyboardTargetBlockReason.spotlightQueryStale.rawValue)
        XCTAssertEqual(commitBlock?["delivery_state"] as? String, KeyboardDeliveryState.fullyDelivered.rawValue)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        session.dispatchEventForTesting(.responseDone)
        await assertEventually { await transport.sentTurns.count == 3 }
        XCTAssertEqual(actions.value, ["press:cmd+a", "press:backspace", "text:Chrome"],
                       "A bare Return in the next round must still wait for new Spotlight results")
    }

    func testEditableNotificationCenterReplyFieldIsNeverExemptedAsPassiveOverlay() {
        // P1 #5: If `com.apple.notificationcenterui` owns an editable AXTextField (inline reply box),
        // Gate 1 MUST reject it with `.axTargetPIDMismatch` and NEVER exempt it or classify `.verified`!
        let chromeProc = KeyboardProcessIdentity(pid: 7101, bundleID: "com.google.Chrome", appName: "Google Chrome")
        let expected = ExpectedKeyboardTarget.app(process: chromeProc, windowID: 4001, intent: .click)
        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: { KeyboardTargetSnapshot(process: chromeProc, windowID: 4001) },
            focusGeneration: { 1 },
            isProcessAlive: { $0.pid == chromeProc.pid },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        ))

        let editableReplyBoxObs = KeyboardTargetSnapshot(
            process: chromeProc,
            windowID: 4001,
            axContext: KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: 7999,
                focusedElementBundleID: "com.apple.notificationcenterui",
                focusedElementAppName: "NotificationCenter",
                role: "AXTextField",
                isEditable: true
            ),
            focusGeneration: 1
        )
        XCTAssertEqual(
            guardObj.preflight(expected: expected, observed: editableReplyBoxObs),
            .mismatch(.axTargetPIDMismatch),
            "Interactive NotificationCenter inline reply box must NEVER be exempted as a passive overlay"
        )

        // Contrast: non-editable passive NotificationCenter element is NOT promoted to `.verified`
        let nonEditableBannerObs = KeyboardTargetSnapshot(
            process: chromeProc,
            windowID: 4001,
            axContext: KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: 7999,
                focusedElementBundleID: "com.apple.notificationcenterui",
                focusedElementAppName: "NotificationCenter",
                role: "AXStaticText",
                isEditable: false
            ),
            focusGeneration: 1
        )
        let nonEditableResult = guardObj.preflight(expected: expected, observed: nonEditableBannerObs)
        XCTAssertNotEqual(nonEditableResult, .verified)
        XCTAssertEqual(nonEditableResult.stateName, "unknown")
    }

    @MainActor
    func testPersistentPIDZeroFailsClosedInGate1AndWatchdogFirstKeyAndMissingWindowIDNeverCountsAsRecovery() async throws {
        // P1 #6 & #7:
        // 1. Direct Gate 1 check: PID == 0 on an established `.app` target MUST fail closed
        //    (`.unconfirmedTargetOwnership`), NEVER allowed through as Electron `.unknown`.
        let chromeProc = KeyboardProcessIdentity(pid: 8101, bundleID: "com.google.Chrome", appName: "Google Chrome")
        let expected = ExpectedKeyboardTarget.app(process: chromeProc, windowID: 5001, intent: .click)
        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: { KeyboardTargetSnapshot(process: KeyboardProcessIdentity(pid: 0), focusGeneration: 1) },
            focusGeneration: { 1 },
            isProcessAlive: { $0.pid == chromeProc.pid },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        ))
        let (pidZeroValidation, _) = guardObj.preflight(expected: expected)
        XCTAssertEqual(pidZeroValidation, .mismatch(.unconfirmedTargetOwnership))

        // 2. End-to-end Gate 1 re-verification failing with persistent PID == 0 MUST fail closed
        //    (never discard `waitForTransientOverlayClearIfNeeded` result and type blindly!).
        let frame = makeFocusGuardFrame(tagByte: 150)
        do {
            let transport = FocusGuardMockTransport()
            let typedTexts = FocusGuardLockedBox<[String]>([])
            let lostOwnership = FocusGuardLockedBox<Bool>(false)
            let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 8101)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { lostOwnership.value ? AppIdentity(name: "Unknown", bundleID: "", pid: 0) : chrome },
                clickAction: { _, _, _, _ in lostOwnership.value = true },
                textAction: { text in typedTexts.mutate { $0.append(text) }; return (true, nil) },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            session.transientOverlayReverifyTimeoutNs = 75_000_000
            session.focusObservationProvider = { _, _ in
                if lostOwnership.value {
                    return ForegroundFocusObservation(
                        rawFrontmost: AppIdentity(name: "Unknown", bundleID: "", pid: 0),
                        disposition: .unknown,
                        evidence: FocusOverlayEvidence(axAvailable: false),
                        expectedAppWindowID: nil
                    )
                }
                return ForegroundFocusObservation(
                    rawFrontmost: chrome,
                    disposition: .interactiveOrSensitive,
                    expectedAppWindowID: 5001
                )
            }

            session.submitTextPrompt("Click and type")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext MustNotLeak\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertTrue(typedTexts.value.isEmpty, "Persistent PID == 0 after Gate 1 re-verification must fail closed")
        }

        // 3. Watchdog first rapid key (`consecutiveRapidPressCount == 0`) with persistent PID == 0 and
        //    empty `ExternalAppTracker.shared.lastExternalApp()` must run re-verification and abort
        //    with ZERO keys posted (never skip re-verify or seed `initialPID = 0`).
        do {
            let savedExternal = ExternalAppTracker.shared.lastExternalApp()
            ExternalAppTracker.shared.clear()
            defer {
                if let savedExternal {
                    ExternalAppTracker.shared.recordCandidate(
                        pid: savedExternal.pid,
                        name: savedExternal.name,
                        bundleID: savedExternal.bundleID
                    )
                } else {
                    ExternalAppTracker.shared.captureFrontmostIfExternal()
                }
            }
            let transport = FocusGuardMockTransport()
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Unknown", bundleID: "", pid: 0) },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            session.transientOverlayReverifyTimeoutNs = 75_000_000
            session.focusObservationProvider = { _, _ in
                ForegroundFocusObservation(
                    rawFrontmost: AppIdentity(name: "Unknown", bundleID: "", pid: 0),
                    disposition: .unknown,
                    evidence: FocusOverlayEvidence(axAvailable: false),
                    expectedAppWindowID: nil
                )
            }

            session.submitTextPrompt("Start burst with PID 0")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press left\npress down\npress right\npress up\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertTrue(pressedKeys.value.isEmpty, "First rapid key with persistent PID == 0 must fail closed with zero keys posted")
        }

        // 4. Watchdog recovery when original `windowID == 5001` was known and `expectedAppWindowID`
        //    becomes `nil` must NOT count as verified recovery.
        do {
            var watchdog = RapidPressBurstWatchdog()
            watchdog.beginIfNeeded(
                initialPID: 8101,
                initialReading: nil,
                priorExecutedSteps: 1,
                initialWindowID: 5001
            )
            let action = watchdog.evaluatePreStepFocus(
                currentPID: 8101,
                currentDisposition: .interactiveOrSensitive,
                currentWindowID: nil,
                queuedPressCountIncludingCurrent: 3
            )
            XCTAssertEqual(action, .pauseAndReverify(.unknown), "Missing windowID when original windowID was known must require re-verification")
        }
    }

    // MARK: - Round-2 Delta P1 Negative-Control Tests

    @MainActor
    func testAlreadyFocusedSaveAsModalSheetIsAllowedWhileNewlyPoppedSheetMidTypingAbortsGate2() async throws {
        // Round-2 #1: Intentional typing into an already-focused "Save As..." modal sheet MUST pass
        // Gates 1, 2, and 3; a newly popped sheet mid-typing (!baseline && current) MUST abort Gate 2!
        let frame = makeFocusGuardFrame(tagByte: 150)
        let textEdit = AppIdentity(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 9101)

        // 1. Already-focused Save As sheet (sheetOpen == true before Gate 1 AND throughout typing) -> ALLOWED!
        do {
            let transport = FocusGuardMockTransport()
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { textEdit },
                clickAction: { _, _, _, _ in },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in 9901 }
            session.liveModalSheetProbeForTesting = { _ in true } // Already focused on Save As sheet!
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in postedChunks.mutate { $0 += 1 } }

            session.submitTextPrompt("Save file as report.txt")
            await assertEventually { await transport.sentTurns.count == 1 }

            let filename = "quarterly-architecture-report-final-2026.txt"
            let expectedChunks = DesktopText.chunkUTF16(filename, maxUnitsPerChunk: DesktopText.unicodeChunkSize).count
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext \(filename)\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, expectedChunks, "Typing into an already-focused Save As modal sheet must complete")
            XCTAssertEqual(pressedKeys.value, ["enter"])
        }

        // 2. Newly popped sheet mid-typing (false at Gate 1 -> true after chunk 2) -> Gate 2 ABORTS!
        do {
            let transport = FocusGuardMockTransport()
            let sheetPopped = FocusGuardLockedBox<Bool>(false)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { textEdit },
                clickAction: { _, _, _, _ in },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in 9901 }
            session.liveModalSheetProbeForTesting = { _ in sheetPopped.value }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 { sheetPopped.value = true }
            }

            session.submitTextPrompt("Type in main editor")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext Typing in editor before unexpected modal sheet appears 123456\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2, "Newly popped modal sheet mid-typing must abort Gate 2")
            XCTAssertTrue(pressedKeys.value.isEmpty)
        }

        // 3. Initially-focused Save As sheet closes mid-typing (true at Gate 1 -> false after chunk 2)
        //    while parent CGWindowID stays 9901 -> Gate 2 MUST abort remaining text & coupled Enter!
        do {
            let transport = FocusGuardMockTransport()
            let sheetOpen = FocusGuardLockedBox<Bool>(true)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { textEdit },
                clickAction: { _, _, _, _ in },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in 9901 }
            session.liveModalSheetProbeForTesting = { _ in sheetOpen.value }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 { sheetOpen.value = false } // Save As sheet dismissed mid-typing!
            }

            session.submitTextPrompt("Save file as quarterly report")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\ntext quarterly-architecture-report-final-2026.txt\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2, "Closing an initially-focused Save As sheet mid-typing must abort Gate 2")
            XCTAssertTrue(pressedKeys.value.isEmpty, "Coupled Enter must not leak into parent document after Save As sheet closes")

            // Direct Gate 3 check: sheet open at Gate 1 (`baselineHasModalSheet == true`), closed before `press enter`.
            let proc = KeyboardProcessIdentity(pid: textEdit.pid, bundleID: textEdit.bundleID, appName: textEdit.name)
            let gate3Guard = KeyboardTargetGuard(probes: .init(
                observeTarget: { KeyboardTargetSnapshot(process: proc, windowID: 9901, hasFocusedModalSheet: false, focusGeneration: 1) },
                focusGeneration: { 1 },
                isProcessAlive: { $0.pid == proc.pid },
                isSecureInputActive: { false },
                isComposerFocused: { false },
                frontmostWindowID: { _ in 9901 },
                hasModalSheet: { _ in false }
            ))
            let tx = KeyboardInputTransaction(
                expectedTarget: .app(process: proc, windowID: 9901, intent: .click),
                baselineFocusGeneration: 1,
                baselineHasModalSheet: true,
                textUTF16Length: 10,
                deliveryState: .fullyDelivered,
                deliveredUTF16Units: 10
            )
            XCTAssertEqual(gate3Guard.verifyCommit(transaction: tx).validation, .mismatch(.windowChanged))
        }
    }

    func testCRLFEmbeddedReturnSplitsCleanlyForGate3() {
        // Round-2 #2: Swift treats `"\r\n"` as one grapheme cluster (`Character`), so scalar scanning
        // MUST split `"Chrome\r\n"` into `text "Chrome"` + deferred `press enter`.
        let crlfCmd = SkydiveAppEvent.Command(kind: .text, rawLine: "text Chrome\\r\\n", text: "Chrome\r\n")
        let split = SpotlightInputPolicy.splitEmbeddedReturnForGate3(crlfCmd)
        XCTAssertEqual(split?.current.kind, .text)
        XCTAssertEqual(split?.current.text, "Chrome")
        XCTAssertEqual(split?.deferred.count, 1)
        XCTAssertEqual(split?.deferred.first?.kind, .press)
        XCTAssertEqual(split?.deferred.first?.keyToken, "enter")

        let crlfWithTail = SkydiveAppEvent.Command(kind: .text, text: "Chrome\r\nExtra")
        let splitTail = SpotlightInputPolicy.splitEmbeddedReturnForGate3(crlfWithTail)
        XCTAssertEqual(splitTail?.current.text, "Chrome")
        XCTAssertEqual(splitTail?.deferred.map(\.kind), [.press, .text])
        XCTAssertEqual(splitTail?.deferred.last?.text, "Extra")
    }

    func testSpotlightDigestIgnoresQueryBarOnlyChangesAndRequiresNonNilBaseline() {
        // Round-2 #3: Changing pixels strictly in the top Spotlight query bar (rows 3..<8) while the
        // results region below (rows 8..<16) is unchanged MUST NOT change `spotlightResultRegionDigest`
        // or satisfy Gate 3! Missing pre-reuse baseline MUST also fail closed.
        let baseThumb = [UInt8](repeating: 90, count: 32 * 20)
        let queryBarEditedThumb: [UInt8] = {
            var buf = baseThumb
            for y in 3..<8 {
                for x in 6..<26 {
                    buf[y * 32 + x] = 230
                }
            }
            return buf
        }()
        let resultsRefreshedThumb: [UInt8] = {
            var buf = queryBarEditedThumb
            for y in 10..<14 {
                for x in 10..<20 {
                    buf[y * 32 + x] = 210
                }
            }
            return buf
        }()

        let baseDigest = SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: baseThumb)
        let queryBarOnlyDigest = SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: queryBarEditedThumb)
        let resultsChangedDigest = SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: resultsRefreshedThumb)

        XCTAssertNotNil(baseDigest)
        XCTAssertEqual(baseDigest, queryBarOnlyDigest, "Query-bar-only edits must NOT mutate results-region digest")
        XCTAssertNotEqual(baseDigest, resultsChangedDigest, "Results-list refresh below query bar must mutate digest")

        let hotState = SpotlightHotReuseState(
            revision: 1,
            queryFocus: .window(8801),
            preReuseQueryText: "2048",
            preReuseResultDigest: nil,
            preReuseVisualDigest: baseDigest,
            expectedQueryText: "Google Chrome"
        )
        let snap = DesktopSession.SpotlightWindowSnapshot(
            campoOverlayWindowIDs: [8801],
            queryFocus: .window(8801),
            queryText: "Google Chrome"
        )
        XCTAssertEqual(
            SpotlightInputPolicy.evaluateHotReuseRefresh(
                state: hotState,
                snapshot: snap,
                elapsedNs: 350_000_000,
                observedVisualDigest: queryBarOnlyDigest
            ),
            .pending("visual_digest_unchanged"),
            "Query-bar-only visual change must NOT authorize Gate 3 Enter"
        )
        XCTAssertEqual(
            SpotlightInputPolicy.evaluateHotReuseRefresh(
                state: hotState,
                snapshot: snap,
                elapsedNs: 50_000_000,
                observedVisualDigest: resultsChangedDigest
            ),
            .refreshed
        )

        // Missing pre-reuse baseline (both preReuseResultDigest and preReuseVisualDigest nil) MUST fail closed!
        let missingBaselineState = SpotlightHotReuseState(
            revision: 1,
            queryFocus: .window(8801),
            preReuseQueryText: "2048",
            preReuseResultDigest: nil,
            preReuseVisualDigest: nil,
            expectedQueryText: "Google Chrome"
        )
        let snapWithArbitraryDigest = DesktopSession.SpotlightWindowSnapshot(
            campoOverlayWindowIDs: [8801],
            queryFocus: .window(8801),
            queryText: "Google Chrome",
            resultDigest: "BetterDisplay · Apple Display Preset"
        )
        XCTAssertEqual(
            SpotlightInputPolicy.evaluateHotReuseRefresh(
                state: missingBaselineState,
                snapshot: snapWithArbitraryDigest,
                elapsedNs: 350_000_000,
                observedVisualDigest: resultsChangedDigest
            ),
            .pending("no_positive_refresh_evidence"),
            "Missing pre-reuse baseline must NEVER allow arbitrary non-empty digest to authorize Enter"
        )
    }

    @MainActor
    func testProductionGate2WiringAbortsWhenCampoSwapsFromWindowAToWindowBAndPostProbeDeadlineRejectsSlowAX() async throws {
        // Round-2 #3 (Campo Window A -> B swap aborts Gate 2) & #4 (post-probe wall-clock deadline check)
        let frame = makeFocusGuardFrame(tagByte: 155)
        let underlyingApp = AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 9201)

        // 1. Campo Window A (7042) swaps to Campo Window B (7099) after chunk 2 -> Gate 2 ABORTS!
        do {
            let transport = FocusGuardMockTransport()
            let activeCampoWindow = FocusGuardLockedBox<Int?>(nil)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { underlyingApp },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    activeCampoWindow.value = 7042
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightSnapshotProbeForTesting = {
                guard let wid = activeCampoWindow.value else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [wid], queryFocus: .window(wid))
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 {
                    activeCampoWindow.value = 7099 // Swapped Campo Window A -> Window B!
                }
            }

            session.submitTextPrompt("Launch via Spotlight")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Google Chrome Search Target Window Swap 123456\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2, "Swapping Campo Window A -> B mid-typing must abort Gate 2")
            XCTAssertTrue(pressedKeys.value.isEmpty)
        }

        // 2. Post-probe monotonic deadline check: even if a slow synchronous AX probe returns refreshed
        //    data, finishing past the 350ms wall-clock deadline MUST fail closed instead of authorizing Enter!
        do {
            let nowBox = FocusGuardLockedBox<TimeInterval>(500.0)
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: FocusGuardMockTransport(),
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { underlyingApp }
                )
            )
            session.monotonicNowProvider = { nowBox.value }
            session.spotlightHotReuseRefreshTimeoutNs = 350_000_000
            session.spotlightWindowSnapshotProvider = {
                // Synchronous probe stalls 420ms (> 350ms deadline!) before returning a refreshed digest.
                nowBox.mutate { $0 += 0.420 }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: .window(7042),
                    queryText: "Google Chrome",
                    resultDigest: "Google Chrome — Application"
                )
            }
            let hotReuse = SpotlightHotReuseState(
                revision: 1,
                queryFocus: .window(7042),
                preReuseQueryText: "2048",
                preReuseResultDigest: "BetterDisplay · Apple Display Preset",
                expectedQueryText: "Google Chrome"
            )
            let outcome = await session.waitForSpotlightHotReuseRefresh(hotReuse, epoch: session.turnEpoch)
            guard case .failed(let reason, _, _) = outcome else {
                return XCTFail("Slow AX probe finishing past 350ms deadline must fail closed, got \(outcome)")
            }
            XCTAssertEqual(reason, .spotlightQueryStale)
        }
    }

    // MARK: - Live Spotlight Gate-2 Transient AX Stall & Multi-Round Continuation Fixes

    @MainActor
    func testProductionGate2MidTypingSucceedsOnTransientAXNilWhileStillAbortingOnWindowDisappearOrSwap() async throws {
        // Reproduces live session `copilot-auto-6a170e41-20261228-214316` where Gate 2 ran the heavy
        // AX query probe + 24-node AX children walk on every 2-char chunk of `"Microsoft Teams"` and
        // aborted at char 12/15 when Campo transiently stalled >50ms (`queryFocus == nil`).
        let frame = makeFocusGuardFrame(tagByte: 162)
        let underlyingApp = AppIdentity(name: "IINA", bundleID: "com.colliderli.iina", pid: 9301)

        // Subcase A: Gate 2 runs lightweight CGWindowList (`identifyFocusedQuery == false`,
        // `includeResultDigest == false`) and succeeds across all 8 chunks of `"Microsoft Teams"`
        // even when AX transiently returns `nil` mid-typing!
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-gate2-ax-stall-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)
            let inTypingPhase = FocusGuardLockedBox<Bool>(false)
            let inFlightQueryFlags = FocusGuardLockedBox<[(identifyFocusedQuery: Bool, includeResultDigest: Bool)]>([])
            let allQueryFlags = FocusGuardLockedBox<[(identifyFocusedQuery: Bool, includeResultDigest: Bool)]>([])
            let postedChunks = FocusGuardLockedBox<[[UInt16]]>([])
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { underlyingApp },
                pressKeysAction: { key, _ in
                    inTypingPhase.value = false
                    if key == "enter" { spotlightOpen.value = false }
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, includeResultDigest in
                allQueryFlags.mutate { $0.append((identifyFocusedQuery, includeResultDigest)) }
                if inTypingPhase.value {
                    inFlightQueryFlags.mutate { $0.append((identifyFocusedQuery, includeResultDigest)) }
                }
                guard spotlightOpen.value else { return DesktopSession.SpotlightWindowSnapshot() }
                // Simulate transient 50ms AX timeout mid-typing (queryFocus == nil) whenever Gate 2
                // polls while window 7042 remains visibly open; Gate 1 & Gate 3 see `.window(7042)`.
                let focus: DesktopSession.SpotlightWindowSnapshot.QueryFocus? =
                    (identifyFocusedQuery && !inTypingPhase.value) ? .window(7042) : nil
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: focus
                )
            }
            let expectedShortChunks = DesktopText.chunkUTF16("Microsoft Teams", maxUnitsPerChunk: 2).count
            session.commandExecutor.delegates.onUnicodeChunkPosted = { chunk in
                let count = postedChunks.mutate { arr -> Int in
                    arr.append(chunk)
                    return arr.count
                }
                // Enter Gate 2 phase after chunk 1 and exit immediately once the final chunk finishes
                // so Gate 3 (before `press enter`) sees normal AX query focus again.
                inTypingPhase.value = (count < expectedShortChunks)
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            let deliveredText = String(utf16CodeUnits: postedChunks.value.flatMap { $0 }, count: postedChunks.value.flatMap { $0 }.count)
            XCTAssertEqual(deliveredText, "Microsoft Teams", "Gate 2 must complete all 15 chars even when AX transiently returns nil mid-typing")
            XCTAssertGreaterThanOrEqual(postedChunks.value.count, 7, "Short-text 2-char chunking must exercise >=7 Gate 2 checks")
            XCTAssertEqual(pressedKeys.value, ["enter"], "Gate 3 commit must succeed after Gate 2 completes")
            XCTAssertFalse(inFlightQueryFlags.value.isEmpty, "Gate 2 must have queried live Spotlight window visibility mid-typing")
            XCTAssertTrue(
                inFlightQueryFlags.value.allSatisfy { !$0.identifyFocusedQuery && !$0.includeResultDigest },
                "Gate 2 in-flight checks must ONLY use lightweight CGWindowList (identifyFocusedQuery=false, includeResultDigest=false), got \(inFlightQueryFlags.value)"
            )
            let coldOpenDigestWalks = allQueryFlags.value.dropFirst().filter { $0.includeResultDigest }
            XCTAssertTrue(
                coldOpenDigestWalks.isEmpty,
                "Cold-open Gate 1 / Gate 2 / Gate 3 must never run the 24-node AX resultDigest walk"
            )
            let events = try readJSONLEvents(from: telemetry)
            let blocked = events.filter { ($0["name"] as? String) == "keyboard.target_guard_blocked" }
            XCTAssertTrue(blocked.isEmpty, "Healthy Spotlight typing must emit zero target guard blocks")
        }

        // Subcase B (Negative Control 1): Spotlight windowID 7042 disappears mid-typing -> Gate 2 ABORTS immediately!
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-gate2-disappear-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let activeWindowID = FocusGuardLockedBox<Int?>(nil)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { underlyingApp },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    activeWindowID.value = 7042
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, _ in
                guard let wid = activeWindowID.value else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [wid],
                    queryFocus: identifyFocusedQuery ? .window(wid) : nil
                )
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 3 { activeWindowID.value = nil } // Spotlight closed after 6 chars!
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 3, "Gate 2 must abort immediately when verified Spotlight windowID disappears")
            XCTAssertTrue(pressedKeys.value.isEmpty)
            let events = try readJSONLEvents(from: telemetry)
            let evt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "in_flight" })
            XCTAssertEqual(evt?["reason"] as? String, KeyboardTargetBlockReason.spotlightNotQueryReady.rawValue)
            XCTAssertEqual(evt?["delivery_state"] as? String, KeyboardDeliveryState.partiallyDelivered.rawValue)
        }

        // Subcase C (Negative Control 2): Spotlight swaps Window A (7042) -> Window B (7099) mid-typing
        // with pure CGWindowList snapshot (`queryFocus == nil`) -> Gate 2 ABORTS immediately!
        do {
            let transport = FocusGuardMockTransport()
            let activeWindowID = FocusGuardLockedBox<Int?>(nil)
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { underlyingApp },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    activeWindowID.value = 7042
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, _ in
                guard let wid = activeWindowID.value else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [wid],
                    queryFocus: identifyFocusedQuery ? .window(wid) : nil
                )
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 3 { activeWindowID.value = 7099 } // Swapped to Window B!
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 3, "Gate 2 must abort immediately when Spotlight swaps from Window A to Window B")
            XCTAssertTrue(pressedKeys.value.isEmpty)
        }

        // Subcase D (Negative Control 3 — Playbook B P1 #1): Coexistence where Window A (7042) STAYS
        // visible while brand-new Window B (7099) appears alongside it -> Gate 2 MUST abort immediately!
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-gate2-coexist-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let visibleWindowIDs = FocusGuardLockedBox<Set<Int>>([])
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { underlyingApp },
                pressKeysAction: { key, _ in pressedKeys.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    visibleWindowIDs.value = [7042]
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, _ in
                let ids = visibleWindowIDs.value
                guard !ids.isEmpty else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: ids,
                    queryFocus: identifyFocusedQuery ? .window(7042) : nil
                )
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 3 {
                    // Window A (7042) stays visible while brand-new Campo Window B (7099) appears!
                    visibleWindowIDs.value = [7042, 7099]
                }
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 3, "Gate 2 must abort when brand-new Campo Window B coexists with still-visible Window A")
            XCTAssertTrue(pressedKeys.value.isEmpty)
            let events = try readJSONLEvents(from: telemetry)
            let evt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "in_flight" })
            XCTAssertEqual(evt?["reason"] as? String, KeyboardTargetBlockReason.spotlightNotQueryReady.rawValue)
            XCTAssertEqual(evt?["delivery_state"] as? String, KeyboardDeliveryState.partiallyDelivered.rawValue)
        }
    }

    @MainActor
    func testMultiRoundSpotlightContinuationPreservesSpotlightIntentWhileUninvitedSpotlightRemainsBlocked() async throws {
        let frame = makeFocusGuardFrame(tagByte: 168)
        let iina = AppIdentity(name: "IINA", bundleID: "com.colliderli.iina", pid: 9401)
        let safari = AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 9402)
        let campoPID: pid_t = 9901

        // Subcase A: Round 1 opens Spotlight (`hotkey spotlight` + partial `text Microsoft Te` without Enter);
        // Round 2 refines with `press cmd+a` + `text Microsoft Teams` + `press enter` while the SAME Spotlight
        // window (7042) remains open over underlying IINA -> MUST preserve `.spotlightHotkey` intent and NOT
        // fail with `sensitive_overlay_active`!
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-multiround-spot-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let activeApp = FocusGuardLockedBox<AppIdentity>(iina)
            let spotlightWindowID = FocusGuardLockedBox<Int?>(nil)
            let typedTexts = FocusGuardLockedBox<[String]>([])
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { activeApp.value },
                textAction: { text in
                    typedTexts.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    if key == "enter" { spotlightWindowID.value = nil }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    spotlightWindowID.value = 7042
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            // Realistic macOS 27.3 Campo physics: frontmostApplication is STILL IINA, while AX focused element
            // belongs to `com.apple.campo` (which triggers `sensitive_overlay_active` if expected degrades to `.app(IINA)`!).
            session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
                observeTarget: {
                    let app = activeApp.value
                    let wid = spotlightWindowID.value
                    let ax: KeyboardAXFocusContext = wid != nil
                        ? KeyboardAXFocusContext(
                            axAvailable: true,
                            focusedElementPID: campoPID,
                            focusedElementBundleID: "com.apple.campo",
                            focusedElementAppName: "Siri",
                            role: "AXTextField",
                            isEditable: true
                        )
                        : KeyboardAXFocusContext(
                            axAvailable: true,
                            focusedElementPID: app.pid,
                            focusedElementBundleID: app.bundleID,
                            focusedElementAppName: app.name,
                            role: "AXWindow",
                            isEditable: false
                        )
                    return KeyboardTargetSnapshot(
                        process: KeyboardProcessIdentity(pid: app.pid, bundleID: app.bundleID, appName: app.name),
                        windowID: 4401,
                        axContext: ax,
                        spotlightState: wid != nil ? .queryReady : .closed,
                        spotlightFocus: wid.map { .window($0) },
                        focusGeneration: 1
                    )
                },
                focusGeneration: { 1 },
                isProcessAlive: { $0.pid > 0 },
                isSecureInputActive: { false },
                isComposerFocused: { false },
                spotlightState: { spotlightWindowID.value != nil ? .queryReady : .closed },
                spotlightFocus: { spotlightWindowID.value.map { .window($0) } },
                spotlightWindowVisible: { expectedWID in spotlightWindowID.value == expectedWID }
            )

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            // Round 1: open Spotlight and type partial query without pressing Enter.
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Te\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertEqual(session.expectedKeyboardTarget, .spotlight(intent: .spotlightHotkey))
            XCTAssertEqual(session.spotlightOpenedByCurrentTurn?.verifiedFocus, .window(7042))

            // Round 2: select all and retype `"Microsoft Teams"` + Enter into the SAME still-open Spotlight window!
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press cmd+a\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }

            XCTAssertEqual(typedTexts.value, ["Microsoft Te", "Microsoft Teams"])
            XCTAssertEqual(pressedKeys.value, ["cmd+a", "enter"])
            // After Enter closed Spotlight, continuation clears `spotlightOpenedByCurrentTurn` automatically.
            XCTAssertNil(session.spotlightOpenedByCurrentTurn)

            let events = try readJSONLEvents(from: telemetry)
            let blocked = events.filter { ($0["name"] as? String) == "keyboard.target_guard_blocked" }
            XCTAssertTrue(blocked.isEmpty, "Multi-round retry inside our own Spotlight window must NOT emit sensitive_overlay_active")
        }

        // Subcase B (Negative Control 1): Uninvited Spotlight/Campo opened externally in a turn that NEVER
        // pressed `hotkey spotlight` MUST still be blocked with `sensitive_overlay_active`!
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-uninvited-spot-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let typedTexts = FocusGuardLockedBox<[String]>([])
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { iina },
                textAction: { text in
                    typedTexts.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
                observeTarget: {
                    KeyboardTargetSnapshot(
                        process: KeyboardProcessIdentity(pid: iina.pid, bundleID: iina.bundleID, appName: iina.name),
                        windowID: 4401,
                        axContext: KeyboardAXFocusContext(
                            axAvailable: true,
                            focusedElementPID: campoPID,
                            focusedElementBundleID: "com.apple.campo",
                            focusedElementAppName: "Siri",
                            role: "AXTextField",
                            isEditable: true
                        ),
                        spotlightState: .queryReady,
                        spotlightFocus: .window(8888),
                        focusGeneration: 1
                    )
                },
                focusGeneration: { 1 },
                isProcessAlive: { $0.pid > 0 },
                isSecureInputActive: { false },
                isComposerFocused: { false },
                spotlightState: { .queryReady },
                spotlightFocus: { .window(8888) },
                spotlightWindowVisible: { $0 == 8888 }
            )

            session.submitTextPrompt("Type into IINA")
            await assertEventually { await transport.sentTurns.count == 1 }
            XCTAssertNil(session.spotlightOpenedByCurrentTurn)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press cmd+a\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertTrue(typedTexts.value.isEmpty, "Uninvited external Spotlight must block `text` at Gate 1")
            XCTAssertFalse(pressedKeys.value.contains("enter"), "Coupled Enter must be aborted when Gate 1 blocks uninvited Spotlight")
            let events = try readJSONLEvents(from: telemetry)
            let blockEvt = events.first(where: {
                ($0["name"] as? String) == "keyboard.target_guard_blocked"
                    && ($0["gate"] as? String) == "preflight"
            })
            XCTAssertEqual(blockEvt?["reason"] as? String, KeyboardTargetBlockReason.sensitiveOverlayActive.rawValue)
            XCTAssertEqual(blockEvt?["expected_intent"] as? String, ExpectedKeyboardTarget.Intent.turnContext.rawValue)
        }

        // Subcase C (Negative Control 2 — Playbook B P1 #2): Strict eager Spotlight ownership binding!
        // 1. Standalone `hotkey spotlight\nstop\n` without verification leaves `spotlightOpenedByCurrentTurn == nil`
        //    so Round 2 never lazily adopts an arbitrary externally opened Campo window.
        // 2. An externally opened frontmost Campo window (`com.apple.campo`) is NEVER adopted by `click`,
        //    `press tab`, or `expected == nil`, even when `spotlightState == .queryReady`.
        // 3. Target app switch mid-turn clears an eagerly bound `spotlightOpenedByCurrentTurn`.
        do {
            // Direct unit check: `expected == nil` must STILL block `.queryReady` external Campo!
            let campoProc = KeyboardProcessIdentity(pid: campoPID, bundleID: "com.apple.campo", appName: "Siri")
            let nilExpectedGuard = KeyboardTargetGuard(probes: .init(
                observeTarget: {
                    KeyboardTargetSnapshot(
                        process: campoProc,
                        spotlightState: .queryReady,
                        spotlightFocus: .window(8888),
                        focusGeneration: 1
                    )
                },
                focusGeneration: { 1 },
                isProcessAlive: { $0.pid > 0 },
                isSecureInputActive: { false },
                isComposerFocused: { false }
            ))
            XCTAssertEqual(
                nilExpectedGuard.preflight(expected: nil).validation,
                .mismatch(.sensitiveOverlayActive),
                "Missing ownership record (`expected == nil`) must NEVER allow an external `.queryReady` Campo window"
            )

            // End-to-end check: frontmost Campo window without `hotkey spotlight` is NEVER adopted via `click` or `press tab`!
            let campoApp = AppIdentity(name: "Siri", bundleID: "com.apple.campo", pid: campoPID)
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-no-adopt-campo-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let typedTexts = FocusGuardLockedBox<[String]>([])

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { campoApp },
                clickAction: { _, _, _, _ in },
                textAction: { text in typedTexts.mutate { $0.append(text) }; return (true, nil) },
                pressKeysAction: { _, _ in true },
                postActionSleep: { _ in }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
                observeTarget: {
                    KeyboardTargetSnapshot(
                        process: campoProc,
                        spotlightState: .queryReady,
                        spotlightFocus: .window(8888),
                        focusGeneration: 1
                    )
                },
                focusGeneration: { 1 },
                isProcessAlive: { $0.pid > 0 },
                isSecureInputActive: { false },
                isComposerFocused: { false }
            )

            session.submitTextPrompt("Click and type")
            await assertEventually { await transport.sentTurns.count == 1 }
            XCTAssertNil(session.expectedKeyboardTarget)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("click\npress tab\ntext MustNotAdoptCampo\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertTrue(typedTexts.value.isEmpty, "Non-Spotlight click/shortcut must NEVER adopt an externally frontmost Campo window")
            let events = try readJSONLEvents(from: telemetry)
            let blockEvt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "preflight" })
            XCTAssertEqual(blockEvt?["reason"] as? String, KeyboardTargetBlockReason.sensitiveOverlayActive.rawValue)
        }

        // Subcase D (Playbook B P1 #2 + #3): Eager binding + target-app switch invalidation +
        // Round-2 Spotlight retype Gate-3 hot-reuse refresh enforcement!
        do {
            // 1. Round 1 `hotkey spotlight\ntext Microsoft Te\n` eagerly binds window 7042;
            //    Round 2 `press cmd+a\ntext Microsoft Teams\npress enter\n` with STALE resultDigest
            //    MUST abort `press enter` at Gate 3 with `.spotlightQueryStale`!
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-round2-hotreuse-stale-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let activeApp = FocusGuardLockedBox<AppIdentity>(iina)
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)
            let currentQuery = FocusGuardLockedBox<String>("")
            let resultDigest = FocusGuardLockedBox<String>("Round1 Early Placeholder")
            let typedTexts = FocusGuardLockedBox<[String]>([])
            let pressedKeys = FocusGuardLockedBox<[String]>([])

            let shouldRefreshOnNextText = FocusGuardLockedBox<Bool>(false)
            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { activeApp.value },
                textAction: { text in
                    typedTexts.mutate { $0.append(text) }
                    currentQuery.value = text
                    if shouldRefreshOnNextText.value {
                        resultDigest.value = "Microsoft Teams — Application"
                    }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.spotlightHotReuseRefreshTimeoutNs = 100_000_000
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, includeResultDigest in
                guard spotlightOpen.value else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: identifyFocusedQuery ? .window(7042) : nil,
                    queryText: identifyFocusedQuery ? currentQuery.value : nil,
                    resultDigest: (identifyFocusedQuery && includeResultDigest) ? resultDigest.value : nil
                )
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            // Round 1 opens Spotlight and types partial query -> eagerly binds window 7042!
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Te\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(session.expectedKeyboardTarget, .spotlight(intent: .spotlightHotkey))
            XCTAssertEqual(session.spotlightOpenedByCurrentTurn?.verifiedFocus, .window(7042))
            XCTAssertEqual(
                session.spotlightOpenedByCurrentTurn?.requiresHotReuseRefreshOnNextText,
                true,
                "Continuation into our still-open Spotlight window must arm fresh Gate-3 baseline capture before Round-2 text"
            )

            // Delayed Round-1 result arrives BETWEEN Round 1 and Round 2 (while LLM is thinking!).
            // Because baseline is captured immediately before Round-2 `text` executes (NOT prematurely
            // at Round-1 end), this delayed Round-1 result MUST NOT falsely satisfy Round-2 Gate 3!
            resultDigest.value = "Microsoft Edge — Application"

            // Round 2 retypes `"Microsoft Teams"` + Enter while resultDigest stays `"Microsoft Edge — Application"`
            // -> Gate 3 MUST still block Enter as stale!
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press cmd+a\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }

            XCTAssertEqual(typedTexts.value, ["Microsoft Te", "Microsoft Teams"])
            XCTAssertEqual(pressedKeys.value, ["cmd+a"], "Gate 3 must abort Return when Round-2 retype results stay stale")
            let events = try readJSONLEvents(from: telemetry)
            let commitEvt = events.first(where: { ($0["name"] as? String) == "keyboard.target_guard_blocked" && ($0["gate"] as? String) == "commit" })
            XCTAssertEqual(commitEvt?["reason"] as? String, KeyboardTargetBlockReason.spotlightQueryStale.rawValue)
            XCTAssertEqual(commitEvt?["delivery_state"] as? String, KeyboardDeliveryState.fullyDelivered.rawValue)

            // Round 3: after Round-3 `text` types `"Microsoft Teams"`, Spotlight refreshes its results
            // from `"Microsoft Edge — Application"` -> `"Microsoft Teams — Application"` -> Gate 3 PERMITS Enter!
            shouldRefreshOnNextText.value = true
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press cmd+a\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 4 }
            XCTAssertEqual(pressedKeys.value, ["cmd+a", "cmd+a", "enter"], "Refreshed Round-3 result digest must permit Gate-3 Return")

            // Switching underlying app from IINA -> Safari invalidates and clears `spotlightOpenedByCurrentTurn`.
            activeApp.value = safari
            XCTAssertFalse(session.refreshAgentOpenedSpotlightIfStillActive(epoch: session.turnEpoch))
            XCTAssertNil(session.spotlightOpenedByCurrentTurn)
        }
    }
}

extension FocusGuardAndSpotlightTests {
    @MainActor
    func testIncidentBChromeOmniboxDropdownVersusRealWindowOrModalChange() async throws {
        enum Change: CaseIterable { case omnibox, otherWindow, modal, modalDuringShortcut }
        let frame = makeFocusGuardFrame()
        let chrome = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 6201)
        let url = "https://example.test/omnibox-a-long-address-that-spans-several-chunks"
        let chunks = DesktopText.chunkUTF16(url)
        XCTAssertGreaterThan(chunks.count, 1)

        for change in Change.allCases {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let telemetry = TelemetryLogger(directory: dir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let keys = FocusGuardLockedBox<[String]>([])
            let posted = FocusGuardLockedBox<[[UInt16]]>([])
            let shifted = FocusGuardLockedBox(false)
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { chrome },
                    pressKeysAction: { key, _ in
                        if key == "cmd+l", change == .modalDuringShortcut { shifted.value = true }
                        keys.mutate { $0.append(key) }
                        return true
                    },
                    postActionSleep: { _ in }
                )
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveWindowIDProbeForTesting = { _ in
                // The main window stays put. When focus moves to B it must beat A even if CG
                // still reports A. The dropdown, by contrast, changes CG z-order alone.
                SecureInputFocus.keyboardWindowID(
                    axID: { attribute in
                        switch attribute {
                        case "AXFocusedWindow":
                            guard shifted.value else { return 9001 }
                            return change == .otherWindow ? 9002 : nil
                        case "AXMainWindow": return 9001
                        default: return nil
                        }
                    },
                    cgFallback: { shifted.value && change == .omnibox ? 9900 : 9001 }
                )
            }
            session.liveModalSheetProbeForTesting = { _ in
                shifted.value && (change == .modal || change == .modalDuringShortcut)
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { chunk in
                posted.mutate { $0.append(chunk) }
                shifted.value = true
            }

            session.submitTextPrompt("Open this address in Chrome")
            await assertEventually { await transport.sentTurns.count == 1 }
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press cmd+l\ntext \(url)\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            if change == .omnibox {
                XCTAssertEqual(posted.value, chunks)
                XCTAssertEqual(keys.value, ["cmd+l", "enter"])
                continue
            }
            let expectedChunks = change == .modalDuringShortcut ? [] : [chunks[0]]
            XCTAssertEqual(posted.value, expectedChunks, "\(change)")
            XCTAssertEqual(keys.value, ["cmd+l"], "\(change)")
            let event = try readJSONLEvents(from: telemetry).first {
                $0["name"] as? String == "keyboard.target_guard_blocked"
            }
            XCTAssertEqual(event?["reason"] as? String, "window_changed")
            XCTAssertEqual(event?["gate"] as? String, change == .modalDuringShortcut ? "preflight" : "in_flight")
            XCTAssertEqual(event?["delivery_state"] as? String, change == .modalDuringShortcut ? "not_started" : "partially_delivered")

            // Even restoring the original window cannot make a partially typed URL safe to submit.
            shifted.value = false
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }
            XCTAssertEqual(keys.value, ["cmd+l"], "\(change) must block continuation Enter")
            XCTAssertEqual(posted.value, expectedChunks)
        }
    }

    // MARK: - RT24 Spotlight 4-State (.resultReady), WeChat Red Line, Sticky Re-Probe & Cross-Round Self-Heal

    func testSpotlightFourStateClassificationActionEnforcementAndRedLine() {
        typealias Snapshot = DesktopSession.SpotlightWindowSnapshot

        // 1. 4-state SpotlightInputPolicy.classify truth table + geometry + AX signal (a) evaluator.
        let closedSnap = Snapshot()
        XCTAssertEqual(SpotlightInputPolicy.classify(closedSnap), .closed)
        XCTAssertEqual(SpotlightInputPolicy.classify(nil), .closed)

        let actionOnlyPill = Snapshot(
            campoOverlayWindowIDs: [2042],
            queryFocus: nil,
            resultReadyWindowID: nil,
            fullSizeSearchPanelWindowIDs: []
        )
        XCTAssertEqual(SpotlightInputPolicy.classify(actionOnlyPill), .actionOnly)

        // Narrow Campo pill with bounds failing full-size check NEVER becomes .resultReady.
        let narrowPillWithResultID = Snapshot(
            campoOverlayWindowIDs: [2042],
            queryFocus: nil,
            resultReadyWindowID: 2042,
            fullSizeSearchPanelWindowIDs: []
        )
        XCTAssertEqual(SpotlightInputPolicy.classify(narrowPillWithResultID), .actionOnly)
        XCTAssertFalse(
            DesktopSession.isFullSizeSpotlightSearchPanel(
                source: .campoSearchBar,
                bounds: CGRect(x: 400, y: 200, width: 500, height: 52)
            )
        )
        XCTAssertTrue(
            DesktopSession.isFullSizeSpotlightSearchPanel(
                source: .campoSearchBar,
                bounds: CGRect(x: 400, y: 200, width: 640, height: 57)
            )
        )
        XCTAssertTrue(
            DesktopSession.isFullSizeSpotlightSearchPanel(
                source: .campoSearchBar,
                bounds: CGRect(x: 400, y: 200, width: 500, height: 340)
            )
        )

        // Full-size Spotlight search panel with positive signal (a) -> .resultReady.
        let resultReadySnap = Snapshot(
            campoOverlayWindowIDs: [7042],
            queryFocus: nil,
            resultReadyWindowID: 7042,
            fullSizeSearchPanelWindowIDs: [7042],
            queryText: "Microsoft Teams"
        )
        XCTAssertEqual(SpotlightInputPolicy.classify(resultReadySnap), .resultReady)

        // Bare Siri/Campo App Intent AXButton pill with NO query field and NO result list -> NOT resultReady!
        XCTAssertFalse(
            DesktopSession.evaluateSpotlightAXResultReadiness(
                appFocusedRole: "AXButton",
                appFocusedInBounds: true,
                appFocusedWindowMatches: true,
                nonEmptyQueryText: nil,
                hasQueryFieldInWindow: false,
                hasResultListOrRowInWindow: false,
                hasSelectedResultRow: false
            )
        )
        // Spotlight window with non-empty search text field OR focused AXRow OR inline chip with query field -> resultReady!
        XCTAssertTrue(
            DesktopSession.evaluateSpotlightAXResultReadiness(
                appFocusedRole: nil,
                appFocusedInBounds: false,
                appFocusedWindowMatches: false,
                nonEmptyQueryText: "Microsoft Teams",
                hasQueryFieldInWindow: true,
                hasResultListOrRowInWindow: false,
                hasSelectedResultRow: false
            )
        )
        XCTAssertTrue(
            DesktopSession.evaluateSpotlightAXResultReadiness(
                appFocusedRole: "AXRow",
                appFocusedInBounds: true,
                appFocusedWindowMatches: true,
                nonEmptyQueryText: nil,
                hasQueryFieldInWindow: false,
                hasResultListOrRowInWindow: true,
                hasSelectedResultRow: false
            )
        )
        XCTAssertTrue(
            DesktopSession.evaluateSpotlightAXResultReadiness(
                appFocusedRole: "AXButton",
                appFocusedInBounds: true,
                appFocusedWindowMatches: true,
                nonEmptyQueryText: nil,
                hasQueryFieldInWindow: true,
                hasResultListOrRowInWindow: false,
                hasSelectedResultRow: false
            )
        )

        // 2. Red line: external editable focus (WeChat AXTextArea) ALWAYS blocks BOTH .queryReady and .resultReady!
        let weChatLeakQuery = Snapshot(
            campoOverlayWindowIDs: [7042],
            queryFocus: .window(7042),
            resultReadyWindowID: 7042,
            externalEditableFocusDetected: true,
            fullSizeSearchPanelWindowIDs: [7042]
        )
        XCTAssertEqual(SpotlightInputPolicy.classify(weChatLeakQuery), .actionOnly)

        // 3. Action-specific enforcement in KeyboardTargetGuard.preflight:
        let weChatProc = KeyboardProcessIdentity(pid: 5501, bundleID: "com.tencent.xinWeChat", appName: "WeChat")
        let spotlightTarget = ExpectedKeyboardTarget.spotlight(intent: .spotlightHotkey)
        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: { KeyboardTargetSnapshot(process: weChatProc, focusGeneration: 1) },
            focusGeneration: { 1 },
            isProcessAlive: { $0.pid > 0 },
            isSecureInputActive: { false },
            isComposerFocused: { false }
        ))

        let resultReadyObs = KeyboardTargetSnapshot(
            process: weChatProc,
            axContext: KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: weChatProc.pid,
                focusedElementBundleID: weChatProc.bundleID,
                focusedElementAppName: weChatProc.appName,
                role: "AXWindow",
                isEditable: false
            ),
            spotlightState: .resultReady,
            spotlightResultReadyWindowID: 7042,
            spotlightVisibleWindowIDs: [7042],
            focusGeneration: 1
        )
        // Typing/editing requires `.queryReady` -> blocked on `.resultReady`!
        XCTAssertEqual(
            guardObj.preflight(expected: spotlightTarget, observed: resultReadyObs, spotlightRequirement: .queryReady),
            .mismatch(.spotlightNotQueryReady),
            "Typing/editing must still require .queryReady and reject .resultReady"
        )
        // Submit/selection accepts `.resultReady`!
        XCTAssertEqual(
            guardObj.preflight(expected: spotlightTarget, observed: resultReadyObs, spotlightRequirement: .queryOrResultReady),
            .verified,
            "Submit/selection commands must accept .resultReady when external app does not hold editable focus"
        )

        // Red line in KeyboardTargetGuard.preflight: WeChat editable AXTextArea ALWAYS blocks `.resultReady`!
        let weChatEditableObs = KeyboardTargetSnapshot(
            process: weChatProc,
            axContext: KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: weChatProc.pid,
                focusedElementBundleID: weChatProc.bundleID,
                focusedElementAppName: weChatProc.appName,
                role: "AXTextArea",
                isEditable: true
            ),
            spotlightState: .resultReady,
            spotlightResultReadyWindowID: 7042,
            spotlightVisibleWindowIDs: [7042],
            focusGeneration: 1
        )
        XCTAssertEqual(
            guardObj.preflight(expected: spotlightTarget, observed: weChatEditableObs, spotlightRequirement: .queryOrResultReady),
            .mismatch(.spotlightNotQueryReady),
            "WeChat editable AXTextArea focus in systemWide MUST hard-block .resultReady (0% key leakage)"
        )

        // `.actionOnly` and `.closed` STILL block BOTH typing AND submit/selection!
        for blockedState in [SpotlightOverlayState.actionOnly, .closed] {
            let blockedObs = KeyboardTargetSnapshot(
                process: weChatProc,
                spotlightState: blockedState,
                focusGeneration: 1
            )
            XCTAssertEqual(
                guardObj.preflight(expected: spotlightTarget, observed: blockedObs, spotlightRequirement: .queryReady),
                .mismatch(.spotlightNotQueryReady)
            )
            XCTAssertEqual(
                guardObj.preflight(expected: spotlightTarget, observed: blockedObs, spotlightRequirement: .queryOrResultReady),
                .mismatch(.spotlightNotQueryReady)
            )
        }
    }

    func testStickyActionOnlyReProbeBugFixedInVerifyCommitForQueryReadyAndResultReady() {
        let weChatProc = KeyboardProcessIdentity(pid: 5501, bundleID: "com.tencent.xinWeChat", appName: "WeChat")
        let tx = KeyboardInputTransaction(
            expectedTarget: .spotlight(intent: .spotlightHotkey),
            baselineFocusGeneration: 7,
            baselineSpotlightFocus: .window(7042),
            textUTF16Length: 15,
            deliveryState: .fullyDelivered,
            deliveredUTF16Units: 15
        )

        // Case 1: Dynamic `observeTarget` returns `.actionOnly` on probe #1, recovers `.queryReady` on probe #2.
        for recoveredState in [SpotlightOverlayState.queryReady, .resultReady] {
            let calls = FocusGuardLockedBox<Int>(0)
            let guardObj = KeyboardTargetGuard(probes: .init(
                observeTarget: {
                    let idx = calls.mutate { v -> Int in v += 1; return v }
                    if idx == 1 {
                        return KeyboardTargetSnapshot(
                            process: weChatProc,
                            spotlightState: .actionOnly,
                            spotlightFocus: nil,
                            spotlightVisibleWindowIDs: [7042],
                            focusGeneration: 7
                        )
                    }
                    return KeyboardTargetSnapshot(
                        process: weChatProc,
                        spotlightState: recoveredState,
                        spotlightFocus: recoveredState == .queryReady ? .window(7042) : nil,
                        spotlightResultReadyWindowID: recoveredState == .resultReady ? 7042 : nil,
                        spotlightVisibleWindowIDs: [7042],
                        focusGeneration: 7
                    )
                },
                focusGeneration: { 7 },
                isProcessAlive: { $0.pid > 0 },
                isSecureInputActive: { false },
                isComposerFocused: { false }
            ))
            let (validation, observed) = guardObj.verifyCommit(transaction: tx)
            XCTAssertEqual(validation, .verified, "Re-probe recovering \(recoveredState.rawValue) must NOT keep rejecting with stale action_only")
            XCTAssertEqual(observed.spotlightState, recoveredState, "verifyCommit must return the newly acquired fresh snapshot")
            XCTAssertEqual(calls.value, 2)
        }

        // Case 2: Production `makeKeyboardTargetGuard()` pattern — frozen stale `.actionOnly` snapshot
        // in `observeTarget`, while live `spotlightSnapshot` probe recovers `.resultReady` (or `.queryReady`)!
        let staleFrozen = KeyboardTargetSnapshot(
            process: weChatProc,
            spotlightState: .actionOnly,
            spotlightFocus: nil,
            spotlightVisibleWindowIDs: [7042],
            focusGeneration: 7
        )
        let freshSnapGuard = KeyboardTargetGuard(probes: .init(
            observeTarget: { staleFrozen },
            focusGeneration: { 7 },
            isProcessAlive: { $0.pid > 0 },
            isSecureInputActive: { false },
            isComposerFocused: { false },
            spotlightState: { .resultReady },
            spotlightSnapshot: {
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: nil,
                    resultReadyWindowID: 7042,
                    fullSizeSearchPanelWindowIDs: [7042],
                    queryText: "Microsoft Teams"
                )
            }
        ))
        let (freshValidation, freshObserved) = freshSnapGuard.verifyCommit(transaction: tx)
        XCTAssertEqual(freshValidation, .verified)
        XCTAssertEqual(freshObserved.spotlightState, .resultReady)
        XCTAssertEqual(freshObserved.spotlightResultReadyWindowID, 7042)

        // Negative control: persistent `.actionOnly` across both probes STILL fails closed!
        let persistentActionOnlyGuard = KeyboardTargetGuard(probes: .init(
            observeTarget: { staleFrozen },
            focusGeneration: { 7 },
            isProcessAlive: { $0.pid > 0 },
            isSecureInputActive: { false },
            isComposerFocused: { false },
            spotlightState: { .actionOnly },
            spotlightSnapshot: {
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: nil,
                    resultReadyWindowID: nil,
                    fullSizeSearchPanelWindowIDs: []
                )
            }
        ))
        let (blockedValidation, blockedObserved) = persistentActionOnlyGuard.verifyCommit(transaction: tx)
        XCTAssertEqual(blockedValidation, .mismatch(.spotlightNotQueryReady))
        XCTAssertEqual(blockedObserved.spotlightState, .actionOnly)
    }

    @MainActor
    func testDesktopSessionResultReadyAllowsEnterAndDownBlocksTextBlocksWeChatLeakAndHealsCrossRound() async throws {
        let frame = makeFocusGuardFrame(tagByte: 185)
        let weChat = AppIdentity(name: "WeChat", bundleID: "com.tencent.xinWeChat", pid: 6601)

        // --- Subcase 1: Live `aee601c7` repro — Gate 1 `.queryReady` for `text Microsoft Teams`,
        //     then Spotlight shifts to `.resultReady` (non-activating panel) for `press down` + `press enter`,
        //     while `text` on `.resultReady` is STILL blocked! ---
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let phase = FocusGuardLockedBox<String>("closed") // "closed" | "query_ready" | "result_ready"

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { weChat },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    // Immediately after typing, macOS 26/27 Spotlight shifts focus to result row #1!
                    phase.value = "result_ready"
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    if key == "enter" { phase.value = "closed" }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    actions.mutate { $0.append("hotkey:\(name)") }
                    phase.value = "query_ready"
                    return (true, "Triggered \(name)")
                }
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
                switch phase.value {
                case "query_ready":
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [7042],
                        queryFocus: .window(7042),
                        fullSizeSearchPanelWindowIDs: [7042],
                        queryText: ""
                    )
                case "result_ready":
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [7042],
                        queryFocus: nil,
                        resultReadyWindowID: 7042,
                        fullSizeSearchPanelWindowIDs: [7042],
                        queryText: "Microsoft Teams"
                    )
                default:
                    return DesktopSession.SpotlightWindowSnapshot()
                }
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            // Round 1: `hotkey spotlight` -> `text Microsoft Teams` (shifts to `.resultReady`) -> `press down` -> `press enter`!
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress down\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertEqual(
                actions.value,
                ["hotkey:spotlight", "text:Microsoft Teams", "press:down", "press:enter"],
                "Spotlight .resultReady must permit `press down` and `press enter` cleanly"
            )

            // Verify `text` is STILL rejected when Spotlight is `.resultReady` (only `.queryReady` allows typing).
            actions.value = []
            phase.value = "closed"
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\ntext ExtraShouldBlock\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }
            XCTAssertEqual(
                actions.value,
                ["hotkey:spotlight", "text:Microsoft Teams"],
                "Second `text` while Spotlight is only `.resultReady` MUST be blocked (typing requires `.queryReady`)"
            )
        }

        // --- Subcase 2 (Negative Control): Underlying WeChat editable field regains focus after `text` ->
        //     `press enter` MUST be hard-blocked with 0% leak into WeChat! ---
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let weChatStoleEditableFocus = FocusGuardLockedBox<Bool>(false)
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { weChat },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    weChatStoleEditableFocus.value = true
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    actions.mutate { $0.append("hotkey:\(name)") }
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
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
                guard spotlightOpen.value else { return DesktopSession.SpotlightWindowSnapshot() }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: weChatStoleEditableFocus.value ? nil : .window(7042),
                    resultReadyWindowID: weChatStoleEditableFocus.value ? 7042 : nil,
                    externalEditableFocusDetected: weChatStoleEditableFocus.value,
                    fullSizeSearchPanelWindowIDs: [7042]
                )
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertEqual(
                actions.value,
                ["hotkey:spotlight", "text:Microsoft Teams"],
                "WeChat editable AX focus red line must hard-block `press enter` with 0% WeChat leak"
            )
            XCTAssertNotNil(session.keyboardFocusLoss)
        }

        // --- Subcase 3: Cross-round self-healing & sticky `action_only` re-probe end-to-end ---
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-crossround-heal-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)
            let transientExternalEditable = FocusGuardLockedBox<Bool>(false)
            let round2ProbeCalls = FocusGuardLockedBox<Int>(0)
            let round2Active = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { weChat },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    // Force Round 1 Gate 3 to revoke the lease (external editable focus momentarily active).
                    transientExternalEditable.value = true
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    if key == "enter" { spotlightOpen.value = false }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    actions.mutate { $0.append("hotkey:\(name)") }
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            session.spotlightWindowSnapshotProvider = {
                guard spotlightOpen.value else { return DesktopSession.SpotlightWindowSnapshot() }
                if !round2Active.value {
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [7042],
                        queryFocus: transientExternalEditable.value ? nil : .window(7042),
                        externalEditableFocusDetected: transientExternalEditable.value,
                        fullSizeSearchPanelWindowIDs: [7042]
                    )
                }
                // Round 2: Spotlight search panel is freshly verified `.resultReady`!
                let call = round2ProbeCalls.mutate { v -> Int in v += 1; return v }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: nil,
                    resultReadyWindowID: call >= 1 ? 7042 : nil,
                    externalEditableFocusDetected: false,
                    fullSizeSearchPanelWindowIDs: [7042],
                    queryText: "Microsoft Teams"
                )
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            // Round 1: `text Microsoft Teams` succeeds, then `press enter` is revoked (lease lost!).
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(actions.value, ["hotkey:spotlight", "text:Microsoft Teams"])
            XCTAssertEqual(session.keyboardFocusLoss?.reason, .spotlightNotQueryReady)
            XCTAssertNotNil(session.revokedSpotlightRecoveryCandidate)

            // Round 2: Attempt `text` first while Spotlight is `.resultReady` -> STILL BLOCKED (`text` never self-heals)!
            round2Active.value = true
            transientExternalEditable.value = false
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("text ShouldNotHealTyping\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }
            XCTAssertEqual(actions.value, ["hotkey:spotlight", "text:Microsoft Teams"])

            // Round 3: Issue `press enter` while the exact same Spotlight search panel is freshly verified
            // `.resultReady` -> self-heals cleanly instead of deadlocking forever on the revoked lease!
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 4 }
            XCTAssertEqual(actions.value, ["hotkey:spotlight", "text:Microsoft Teams", "press:enter"])
            XCTAssertNil(session.keyboardFocusLoss)

            let events = try readJSONLEvents(from: telemetry)
            let healed = events.first { ($0["name"] as? String) == "spotlight.cross_round_self_healed" }
            XCTAssertEqual(healed?["spotlight_state"] as? String, SpotlightOverlayState.resultReady.rawValue)
        }

        // --- Subcase 4: Same-turn continuity signal (b) + sticky `.actionOnly` bounded re-probe recovery ---
        do {
            let transport = FocusGuardMockTransport()
            let actions = FocusGuardLockedBox<[String]>([])
            let spotlightOpen = FocusGuardLockedBox<Bool>(false)
            let postTextProbes = FocusGuardLockedBox<Int>(0)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { weChat },
                textAction: { text in
                    actions.mutate { $0.append("text:\(text)") }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    actions.mutate { $0.append("press:\(key)") }
                    if key == "enter" { spotlightOpen.value = false }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    actions.mutate { $0.append("hotkey:\(name)") }
                    spotlightOpen.value = true
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                actionGate: ActionGate(),
                environment: env
            )
            // After `text Microsoft Teams`, probe #1 returns transient `.actionOnly`, probe #2 recovers `.resultReady`!
            session.spotlightWindowSnapshotProvider = {
                guard spotlightOpen.value else { return DesktopSession.SpotlightWindowSnapshot() }
                if !actions.value.contains("text:Microsoft Teams") {
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [7042],
                        queryFocus: .window(7042),
                        fullSizeSearchPanelWindowIDs: [7042]
                    )
                }
                let p = postTextProbes.mutate { v -> Int in v += 1; return v }
                if p == 1 {
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: [7042],
                        queryFocus: nil,
                        resultReadyWindowID: nil,
                        fullSizeSearchPanelWindowIDs: [7042]
                    )
                }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: nil,
                    resultReadyWindowID: 7042,
                    fullSizeSearchPanelWindowIDs: [7042],
                    queryText: "Microsoft Teams"
                )
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }

            XCTAssertEqual(
                actions.value,
                ["hotkey:spotlight", "text:Microsoft Teams", "press:enter"],
                "First probe `.actionOnly` followed by second probe `.resultReady` must succeed cleanly"
            )
            XCTAssertGreaterThanOrEqual(postTextProbes.value, 2)
        }
    }

    @MainActor
    func testExternalEditableFocusOverridesStaleQueryReadyAndPartialDeliveryBlocksCrossRoundSelfHeal() async throws {
        let weChatProc = KeyboardProcessIdentity(pid: 6701, bundleID: "com.tencent.xinWeChat", appName: "WeChat")
        let weChatAX = KeyboardAXFocusContext(
            axAvailable: true,
            focusedElementPID: weChatProc.pid,
            focusedElementBundleID: weChatProc.bundleID,
            focusedElementAppName: weChatProc.appName,
            role: "AXTextArea",
            isEditable: true
        )
        let spotlightTarget = ExpectedKeyboardTarget.spotlight(intent: .spotlightHotkey)

        // --- Negative Control P1 #1 (`KeyboardTargetGuard.swift:509`):
        //     Pre-populated/stale `observed.spotlightState == .queryReady` MUST NEVER override
        //     live external editable focus (WeChat `AXTextArea`) in `preflight` OR `verifyCommit`! ---
        let staleQueryReadyWithWeChatAX = KeyboardTargetSnapshot(
            process: weChatProc,
            axContext: weChatAX,
            spotlightState: .queryReady,
            spotlightFocus: .window(7042),
            spotlightVisibleWindowIDs: [7042],
            focusGeneration: 5
        )
        let guardObj = KeyboardTargetGuard(probes: .init(
            observeTarget: { staleQueryReadyWithWeChatAX },
            focusGeneration: { 5 },
            isProcessAlive: { $0.pid > 0 },
            isSecureInputActive: { false },
            isComposerFocused: { false },
            spotlightState: { .queryReady },
            spotlightFocus: { .window(7042) }
        ))
        XCTAssertEqual(
            guardObj.preflight(expected: spotlightTarget, observed: staleQueryReadyWithWeChatAX, spotlightRequirement: .queryReady),
            .mismatch(.spotlightNotQueryReady),
            "Live external editable AX focus must beat stale/pre-populated .queryReady in Gate 1 typing"
        )
        XCTAssertEqual(
            guardObj.preflight(expected: spotlightTarget, observed: staleQueryReadyWithWeChatAX, spotlightRequirement: .queryOrResultReady),
            .mismatch(.spotlightNotQueryReady),
            "Live external editable AX focus must beat stale/pre-populated .queryReady in Gate 1 submit"
        )
        let tx = KeyboardInputTransaction(
            expectedTarget: spotlightTarget,
            baselineFocusGeneration: 5,
            baselineSpotlightFocus: .window(7042),
            textUTF16Length: 15,
            deliveryState: .fullyDelivered,
            deliveredUTF16Units: 15
        )
        XCTAssertEqual(
            guardObj.verifyCommit(transaction: tx, spotlightRequirement: .queryOrResultReady).validation,
            .mismatch(.spotlightNotQueryReady),
            "Live external editable AX focus must beat stale/pre-populated .queryReady in Gate 3 verifyCommit"
        )

        // --- Negative Control P1 #2 (`SessionCaptureCoordinator.swift:1806`):
        //     Cross-round `.resultReady` self-healing MUST NEVER bypass `.partiallyDelivered`
        //     or `.submissionUncertain` guards (partial text must never blindly submit Enter)! ---
        let frame = makeFocusGuardFrame(tagByte: 190)
        let weChat = AppIdentity(name: "WeChat", bundleID: "com.tencent.xinWeChat", pid: 6701)

        // 2a. End-to-end: Gate 2 aborts multi-chunk Spotlight `text` mid-typing -> `partiallyDelivered`.
        //     Round 2 sees Spotlight freshly `.resultReady` and tries `press enter` -> MUST remain blocked!
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-no-partial-selfheal-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
            let transport = FocusGuardMockTransport()
            let postedChunks = FocusGuardLockedBox<Int>(0)
            let pressedKeys = FocusGuardLockedBox<[String]>([])
            let spotlightVisibleIDs = FocusGuardLockedBox<Set<Int>>([])
            let round2ResultReady = FocusGuardLockedBox<Bool>(false)

            let env = DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { weChat },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    spotlightVisibleIDs.value = [7042]
                    return (true, "Triggered \(name)")
                }
            )
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env
            )
            var settings = session.commandExecutor.settings
            settings.postEvents = false
            session.commandExecutor.updateSettings(settings)
            session.liveSpotlightLiveQueryForTesting = { identifyFocusedQuery, _ in
                let ids = spotlightVisibleIDs.value
                guard !ids.isEmpty else { return DesktopSession.SpotlightWindowSnapshot() }
                if round2ResultReady.value {
                    return DesktopSession.SpotlightWindowSnapshot(
                        campoOverlayWindowIDs: ids,
                        queryFocus: nil,
                        resultReadyWindowID: 7042,
                        fullSizeSearchPanelWindowIDs: ids,
                        queryText: "Micro"
                    )
                }
                return DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: ids,
                    queryFocus: identifyFocusedQuery ? .window(7042) : nil,
                    fullSizeSearchPanelWindowIDs: ids
                )
            }
            session.commandExecutor.delegates.onUnicodeChunkPosted = { _ in
                let n = postedChunks.mutate { v -> Int in v += 1; return v }
                if n == 2 {
                    // Simulate transient window disappearance mid-typing -> Gate 2 aborts with `.partiallyDelivered`!
                    spotlightVisibleIDs.value = []
                }
            }

            session.submitTextPrompt("Open Microsoft Teams")
            await assertEventually { await transport.sentTurns.count == 1 }

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Microsoft Teams Full Query\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 2 }
            XCTAssertEqual(postedChunks.value, 2)
            XCTAssertTrue(pressedKeys.value.isEmpty)
            XCTAssertEqual(session.keyboardFocusLoss?.delivery, .partiallyDelivered)

            // Round 2: Spotlight reappears on the same window as `.resultReady`; `press enter` MUST stay blocked!
            spotlightVisibleIDs.value = [7042]
            round2ResultReady.value = true
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            session.dispatchEventForTesting(.responseDone)
            await assertEventually { await transport.sentTurns.count == 3 }
            XCTAssertTrue(pressedKeys.value.isEmpty, "Partial delivery must NEVER self-heal to blindly press Enter")
            XCTAssertNotNil(session.keyboardFocusLoss)

            let events = try readJSONLEvents(from: telemetry)
            XCTAssertNil(
                events.first { ($0["name"] as? String) == "spotlight.cross_round_self_healed" },
                "Must not emit cross_round_self_healed after partiallyDelivered loss"
            )
        }

        // 2b. Direct guard check: even if `revokedSpotlightRecoveryCandidate` were populated,
        //     `.partiallyDelivered` and `.submissionUncertain` losses are ALWAYS rejected by
        //     `trySelfHealRevokedSpotlightForSubmitIfEligible`.
        do {
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: FocusGuardMockTransport(),
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { weChat },
                    postActionSleep: { _ in }
                )
            )
            session.spotlightWindowSnapshotProvider = {
                DesktopSession.SpotlightWindowSnapshot(
                    campoOverlayWindowIDs: [7042],
                    queryFocus: nil,
                    resultReadyWindowID: 7042,
                    fullSizeSearchPanelWindowIDs: [7042],
                    queryText: "Micro"
                )
            }
            let enterCmd = SkydiveAppEvent.Command(kind: .press, rawLine: "press enter", keyToken: "enter")
            for unsafeDelivery in [KeyboardDeliveryState.partiallyDelivered, .submissionUncertain, .submitted] {
                session.keyboardFocusLoss = .init(reason: .spotlightNotQueryReady, delivery: unsafeDelivery)
                session.revokedSpotlightRecoveryCandidate = .init(
                    turnEpoch: session.turnEpoch,
                    verifiedFocus: .window(7042),
                    underlyingAppPID: weChat.pid,
                    deliveredQueryText: true,
                    verifiedFocusGeneration: ExternalAppTracker.shared.currentFocusGeneration
                )
                XCTAssertNil(
                    session.trySelfHealRevokedSpotlightForSubmitIfEligible(
                        cmd: enterCmd,
                        modifiers: [],
                        epoch: session.turnEpoch
                    ),
                    "Delivery state \(unsafeDelivery.rawValue) must NEVER bypass partial/uncertain delivery guard"
                )
                XCTAssertNotNil(session.keyboardFocusLoss)
            }
        }
    }
}
