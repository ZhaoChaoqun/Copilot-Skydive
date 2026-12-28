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

// MARK: - Comprehensive Negative-Control Tests for Issues #74 & #98

final class FocusGuardAndSpotlightTests: XCTestCase {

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
        session.dispatchEventForTesting(.assistantTextDelta("click 300,300\ntext Hello Electron\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        await assertEventually { await transport.sentTurns.count == 2 }
        XCTAssertEqual(typedTexts.value, ["Hello Electron"], "Non-standard Electron AXWebArea (.unknown) must not be false-positive blocked")
        XCTAssertEqual(pressedKeys.value, ["enter"])

        // 2. Cross-app focus drift AFTER click (prior intent) and BEFORE text -> Gate 1 HARD BLOCKS!
        //    (Verifies `expected` is NEVER self-seeded at `text` time.)
        typedTexts.value = []
        pressedKeys.value = []
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 300,300\n"))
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
        sessionGate3.dispatchEventForTesting(.assistantTextDelta("click 300,300\ntext Draft Text\npress enter\n"))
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
        session.dispatchEventForTesting(.assistantTextDelta("click 200,200\ntext \(longText)\npress enter\n"))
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
}
