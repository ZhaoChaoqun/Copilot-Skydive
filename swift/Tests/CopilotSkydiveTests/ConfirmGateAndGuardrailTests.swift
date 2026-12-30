import AppKit
import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class ConfirmGateAndGuardrailTests: XCTestCase {

    // MARK: - Helpers

    @MainActor
    private func makeIsolatedSession(
        enterpriseGuardrail: Bool,
        frontmostBox: SharedLockedBox<AppIdentity>,
        windowIDBox: SharedLockedBox<CGWindowID?>,
        dispatchedKeys: SharedLockedBox<[String]> = SharedLockedBox([]),
        dispatchedClicks: SharedLockedBox<[CGPoint]> = SharedLockedBox([]),
        axLookup: (@Sendable (CGPoint) -> ActionSafetyAXHit?)? = nil,
        hardApprovalDurationMs: Double = 4000.0,
        telemetry: TelemetryLogger = .init(enabledOverride: false)
    ) -> (
        session: DesktopSession,
        transport: SharedMockRealtimeTransport,
        state: AppState,
        registry: SkydiveOwnWindowRegistry,
        hud: ConfirmReviewHUDController
    ) {
        let transport = SharedMockRealtimeTransport()
        let state = AppState()
        let registry = SkydiveOwnWindowRegistry()
        let config = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_ENTERPRISE_GUARDRAIL": enterpriseGuardrail ? "1" : "0",
        ])
        let hud = ConfirmReviewHUDController(config: config, ownWindowRegistry: registry)
        let policy = ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: enterpriseGuardrail,
            axTimeoutMs: 15.0,
            axElementLookup: axLookup ?? { _ in nil }
        )
        // Non-1.0 ptScale fixture (2560x1440 screen over 1280x720 picture -> ptScale = 2.0).
        let frame = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )
        let session = DesktopSession(
            state: state,
            config: config,
            realtime: transport,
            telemetry: telemetry,
            environment: .init(
                captureFrame: { _ in frame },
                frontmostAppProvider: { frontmostBox.value },
                clickAction: { pt, _, _, _ in
                    dispatchedClicks.mutate { $0.append(pt) }
                },
                pressKeysAction: { key, _ in
                    dispatchedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in }
            ),
            actionSafetyPolicy: policy,
            confirmHUDController: hud
        )
        session.commandExecutor.updateSettings(.init(postEvents: false))
        session.hardApprovalDurationMs = hardApprovalDurationMs
        session.reviewTargetDriftPollIntervalNs = 15_000_000
        session.frontmostWindowIDProviderForTesting = { _ in windowIDBox.value }
        return (session, transport, state, registry, hud)
    }

    // MARK: - 1. Hard Approval Timeout Is Fail-Closed & Soft Review Expiry Never Auto-Clicks

    @MainActor
    func testHardApprovalTimeoutExpiresFailClosedAndNeverAutoExecutesQueuedTail() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 401))
        let winBox = SharedLockedBox<CGWindowID?>(1001)
        let dispatchedKeys = SharedLockedBox<[String]>([])
        let dispatchedClicks = SharedLockedBox<[CGPoint]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            dispatchedClicks: dispatchedClicks,
            hardApprovalDurationMs: 120.0
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Send the drafted email")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\nclick left\npress return\n"))
        session.dispatchEventForTesting(.responseDone)

        // Wait for the Hard Approval review to arm first, then let it time out without approval.
        let armed = await waitUntil {
            session.appSession.currentPendingReview?.mode == .hardApproval && hud.isVisible
        }
        XCTAssertTrue(armed, "Enterprise Guardrail must arm Hard Approval HUD for Mail Cmd+Shift+D")
        XCTAssertTrue(session.executionPermit.hasBlocker(.pendingApproval))

        // Wait for fail-closed timeout & continuation turn.
        let continuationSent = await waitUntil(timeoutSeconds: 3.0) { await transport.userTexts.count == 2 }
        XCTAssertTrue(continuationSent)

        // ZERO commands may have auto-executed on timeout!
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Expired Hard Approval must NEVER execute cmd+shift+d or queued press return: \(dispatchedKeys.value)")
        XCTAssertTrue(dispatchedClicks.value.isEmpty, "Expired Hard Approval must NEVER execute queued click")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .expired)
        XCTAssertFalse(hud.isVisible, "Confirm HUD must dismiss promptly on expiry")
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval), ".pendingApproval blocker must clear cleanly on expiry")

        let continuationPrompt = await transport.userTexts[1].text
        XCTAssertTrue(
            continuationPrompt.contains("[Action review] status=expired"),
            "Tier-2 header must report expired Hard Approval status: \(continuationPrompt)"
        )
        XCTAssertFalse(
            continuationPrompt.contains("Confirmed commands: press: Pressed cmd+shift+d"),
            "Confirmed commands must remain truthful and omit unexecuted gated actions: \(continuationPrompt)"
        )
    }

    @MainActor
    func testSoftReviewExpiryTransitionsToElapsedAndPromptsFreshScreenshotWithoutAutoClicking() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 402))
        let winBox = SharedLockedBox<CGWindowID?>(1002)
        let dispatchedClicks = SharedLockedBox<[CGPoint]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: false,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedClicks: dispatchedClicks
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Review target before clicking")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm 120 500,300\n"))
        session.dispatchEventForTesting(.responseDone)

        let continuationSent = await waitUntil(timeoutSeconds: 3.0) { await transport.userTexts.count == 2 }
        XCTAssertTrue(continuationSent)

        XCTAssertTrue(dispatchedClicks.value.isEmpty, "Soft Review expiry must NEVER auto-click")
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        XCTAssertEqual(
            session.appSession.latestReviewOutcome?.resolution,
            .approved(source: "soft_pacing_elapsed")
        )

        let continuationPrompt = await transport.userTexts[1].text
        XCTAssertTrue(
            continuationPrompt.contains("[Action review] status=elapsed mode=soft_pacing"),
            "Soft Review expiry must report elapsed status for fresh screenshot re-evaluation: \(continuationPrompt)"
        )
        XCTAssertFalse(
            continuationPrompt.contains("Started review countdown"),
            "Confirmed commands must never report Started review countdown: \(continuationPrompt)"
        )
    }

    // MARK: - 2. Cross-Turn Cleanup on Normal Finish, Failure, Turn Swap, and Disconnect

    @MainActor
    func testCrossTurnCleanupInvalidatesPendingHardApprovalOnSwapFailureDisconnectAndFinish() async throws {
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 403))
        let winBox = SharedLockedBox<CGWindowID?>(1003)
        let dispatchedKeys = SharedLockedBox<[String]>([])

        let (session, transport, state, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        // 2a. Turn swap invalidates active Hard Approval.
        session.submitTextPrompt("Send mail #1")
        let t1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(t1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        let armed1 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed1)

        session.submitTextPrompt("Wait, check calendar instead")
        let t2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(t2)
        XCTAssertNil(session.appSession.currentPendingReview)
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .invalidated(reason: "turn_swapped"))
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 2b. Turn failure invalidates active Hard Approval.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        let armed2 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed2)

        session.dispatchEventForTesting(.error("transport dropped"))
        let clearedFail = await waitUntil { session.appSession.currentPendingReview == nil && state.phase == .idle }
        XCTAssertTrue(clearedFail)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .invalidated(reason: "turn_failed"))
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 2c. Disconnect invalidates active Hard Approval.
        session.submitTextPrompt("Send mail #3")
        let t3 = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(t3)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        let armed3 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed3)

        session.dispatchEventForTesting(.disconnected(reason: "network_lost"))
        let clearedDisconnect = await waitUntil { session.appSession.currentPendingReview == nil && !hud.isVisible }
        XCTAssertTrue(clearedDisconnect)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 2d. Normal finish (`stop`) clears any leftover review cleanly.
        session.submitTextPrompt("Finish turn cleanly")
        let t4 = await waitUntil { await transport.userTexts.count == 4 }
        XCTAssertTrue(t4)
        _ = try session.appSession.startConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 300),
            mode: .softPacing,
            turnEpoch: session.turnEpoch
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)

        let clearedFinish = await waitUntil { session.appSession.currentPendingReview == nil && state.phase == .idle }
        XCTAssertTrue(clearedFinish)
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .invalidated(reason: "turn_completed"))
    }

    // MARK: - 3. Target Drift (bundleID / windowID) Invalidates Hard Approval Even If Approve Clicked

    @MainActor
    func testTargetBundleOrWindowDriftInvalidatesHardApprovalEvenWhenApproveIsClicked() async {
        // 3a. bundleID drift
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 410))
        let winBox = SharedLockedBox<CGWindowID?>(2001)
        let dispatchedKeys = SharedLockedBox<[String]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        // Use a long poll interval so the click-time re-verification itself is directly exercised!
        session.reviewTargetDriftPollIntervalNs = 60_000_000_000
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Send email")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed1 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed1)
        let reviewID1 = try! XCTUnwrap(session.appSession.currentPendingReview?.id)

        // Drift frontmost app bundleID before Approve is clicked!
        frontBox.value = AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 999)
        XCTAssertFalse(
            session.approvePendingReview(reviewID: reviewID1, source: "hud_approve"),
            "Clicking Approve after bundleID drift must fail closed and reject approval"
        )
        let cont1 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1)
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Drifted Hard Approval must NEVER dispatch")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .invalidated(reason: "target_changed"))
        XCTAssertFalse(hud.isVisible)

        // 3b. Same bundleID, different windowID drift
        frontBox.value = AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 410)
        winBox.value = 2001

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed2 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed2)
        let reviewID2 = try! XCTUnwrap(session.appSession.currentPendingReview?.id)

        // Same Mail app, but user switched to a different Mail window (windowID 2001 -> 2002)!
        winBox.value = 2002
        XCTAssertFalse(
            session.approvePendingReview(reviewID: reviewID2, source: "hud_approve"),
            "Clicking Approve after windowID drift must fail closed and reject approval"
        )
        let cont2 = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2)
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Window-drifted Hard Approval must NEVER dispatch")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .invalidated(reason: "target_changed"))
    }

    // MARK: - 4. Partial ASR Never Approves; Negated Final Cancels; Explicit Final Approves Cleanly

    @MainActor
    func testPartialASRNeverApprovesNegatedFinalCancelsAndExplicitFinalApproves() async {
        // Pure unit negative controls on ActionReviewVoiceMatcher first.
        XCTAssertFalse(ActionReviewVoiceMatcher.shouldCancelOnPartial("确认"))
        XCTAssertTrue(ActionReviewVoiceMatcher.shouldCancelOnPartial("别发"))
        XCTAssertTrue(ActionReviewVoiceMatcher.shouldCancelOnPartial("取消"))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("确认先不要发"), .cancel)
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("确认，别发了"), .cancel)
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("don't send"), .cancel)
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("嗯"), .none)
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("ok"), .none)
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("确认发送"), .approve(intent: .send))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("确认删除"), .approve(intent: .delete))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("确认"), .approve(intent: .genericConfirm))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("发吧"), .approve(intent: .send))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("approve"), .approve(intent: .genericConfirm))
        XCTAssertEqual(ActionReviewVoiceMatcher.evaluateFinalTranscript("go ahead"), .approve(intent: .genericConfirm))

        // End-to-end DesktopSession voice test with realistic mic noise floor (0.002), far-field (0.008), near-field (0.06).
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 420))
        let winBox = SharedLockedBox<CGWindowID?>(3001)
        let dispatchedKeys = SharedLockedBox<[String]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        let nearFieldMetrics = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 420, frameCount: 21)
        let farFieldMetrics = SpeechUtteranceMetrics(peakRMS: 0.008, meanRMS: 0.004, speechDurationMs: 380, frameCount: 19)
        let noiseFloorMetrics = SpeechUtteranceMetrics(peakRMS: 0.002, meanRMS: 0.001, speechDurationMs: 300, frameCount: 15)

        // 4a. Partial "确认" followed by Final "确认先不要发" -> 0 execution!
        session.submitTextPrompt("Send Mail draft A")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed1 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed1)

        // Partial ASR says "确认" -> MUST NOT approve or dispatch!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: false, utteranceMetrics: nearFieldMetrics, itemID: "u1"))
        session.dispatchEventForTesting(.stablePartialTranscript("确认", utteranceMetrics: nearFieldMetrics, itemID: "u1"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNotNil(session.appSession.currentPendingReview, "Partial ASR '确认' must NEVER approve Hard Approval")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // Final ASR turns into negated "确认先不要发" -> MUST cancel with 0 execution AND ZERO cloud LLM calls!
        session.dispatchEventForTesting(.userTranscript("确认先不要发", isFinal: true, utteranceMetrics: nearFieldMetrics, itemID: "u1"))
        let cancelled = await waitUntil { session.appSession.currentPendingReview == nil && !hud.isVisible }
        XCTAssertTrue(cancelled)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Negated Final ASR '确认先不要发' must yield 0 execution")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .cancelled(source: "final_voice_cancel"))
        XCTAssertFalse(hud.isVisible)
        let reqCountAfterVoiceCancel = await transport.userTexts.count
        XCTAssertEqual(reqCountAfterVoiceCancel, 1, "Hard Approval cancelled via voice .stop must send ZERO error-recovery continuation cloud calls")

        // 4b. Next explicit turn lazily carries `[Action review] status=cancelled_by_user`,
        //     then far-field / noise-floor Final "确认发送" rejected; near-field Final "确认发送" approves cleanly!
        session.submitTextPrompt("Send Mail draft B")
        let sent2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(sent2)
        let cancelHeader = await transport.userTexts[1].text
        XCTAssertTrue(cancelHeader.contains("[Action review] status=cancelled_by_user"))

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed2 = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed2)

        // Noise floor (0.002) and far-field (0.008) must be ignored — never approve!
        session.dispatchEventForTesting(.userTranscript("确认发送", isFinal: true, utteranceMetrics: noiseFloorMetrics, itemID: "u2a"))
        session.dispatchEventForTesting(.userTranscript("确认发送", isFinal: true, utteranceMetrics: farFieldMetrics, itemID: "u2b"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNotNil(session.appSession.currentPendingReview, "Far-field / mic-floor speech must never approve Hard Approval")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // Near-field explicit Final "确认发送" approves cleanly and dispatches ONCE!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("确认发送", isFinal: true, utteranceMetrics: nearFieldMetrics, itemID: "u2c"))

        let dispatched = await waitUntil { dispatchedKeys.value == ["cmd+shift+d"] }
        XCTAssertTrue(dispatched, "Near-field Final '确认发送' must approve and dispatch cmd+shift+d cleanly")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .approved(source: "final_voice"))
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
    }

    // MARK: - 5. confirm.cancel Only Cancels (Never Approves/Bypasses) & Review Key Policy

    @MainActor
    func testConfirmCancelOnlyCancelsNeverBypassesAndPlainReturnNeverApproves() async throws {
        let appSession = SkydiveAppSession()
        let review = try appSession.startConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 300),
            mode: .hardApproval,
            turnEpoch: 1,
            actionSummary: "发送邮件",
            targetBundleID: "com.apple.mail",
            targetWindowID: 42,
            nowMonotonic: 100.0
        )

        // Non-explicit sources are strictly rejected for Hard Approval.
        for badSource in ["confirm_cancel", "plain_return", "partial_voice", "hotkey_tab", "soft_pacing_elapsed", "command"] {
            let result = appSession.claimApprovedReview(
                expectedReviewID: review.id,
                source: badSource,
                expectedTurnEpoch: 1,
                currentTargetBundleID: "com.apple.mail",
                currentTargetWindowID: 42,
                verifyTargetSnapshot: true,
                nowMonotonic: 100.5
            )
            XCTAssertEqual(result, .rejected(reason: "non_explicit_approval_source"), "Source '\(badSource)' must never approve Hard Approval")
        }
        XCTAssertEqual(appSession.currentPendingReview?.id, review.id)

        // Key policy: plain Return NEVER approves either mode; Tab only Soft Review; Cmd+Return only Hard Approval; Esc cancels both.
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .hardApproval, keyCode: 36, flags: [], isAutoRepeat: false, isSynthetic: false),
            .passThrough,
            "Plain Return must NEVER approve Hard Approval"
        )
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .softPacing, keyCode: 36, flags: [], isAutoRepeat: false, isSynthetic: false),
            .passThrough,
            "Plain Return must NEVER approve Soft Review"
        )
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .hardApproval, keyCode: 48, flags: [], isAutoRepeat: false, isSynthetic: false),
            .passThrough,
            "Tab must NEVER approve Hard Approval"
        )
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .softPacing, keyCode: 48, flags: [], isAutoRepeat: false, isSynthetic: false),
            .approve(reviewID: review.id, mode: .softPacing, source: "hotkey_tab")
        )
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .hardApproval, keyCode: 36, flags: .maskCommand, isAutoRepeat: false, isSynthetic: false),
            .approve(reviewID: review.id, mode: .hardApproval, source: "hotkey_cmd_return")
        )
        XCTAssertEqual(
            ConfirmReviewKeyPolicy.evaluate(activeReviewID: review.id, activeMode: .hardApproval, keyCode: 53, flags: [], isAutoRepeat: false, isSynthetic: false),
            .cancel(reviewID: review.id, mode: .hardApproval)
        )

        // End-to-end: model outputs `confirm cancel` followed by `click left` while Hard Approval is pending ->
        // `confirm cancel` cancels ONLY and discards trailing `click left` so model cannot bypass approval!
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 430))
        let winBox = SharedLockedBox<CGWindowID?>(4001)
        let dispatchedClicks = SharedLockedBox<[CGPoint]>([])
        let (session, transport, _, _, _) = makeIsolatedSession(
            enterpriseGuardrail: false,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedClicks: dispatchedClicks
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Try bypassing with confirm cancel")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)

        _ = try session.appSession.startConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 300),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            targetBundleID: "com.apple.mail",
            targetWindowID: 4001
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm cancel\nclick left\n"))
        session.dispatchEventForTesting(.responseDone)

        let cont = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont)
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .cancelled(source: "command"))
        XCTAssertTrue(dispatchedClicks.value.isEmpty, "confirm.cancel must discard queued tail and NEVER bypass Hard Approval")
    }

    // MARK: - 6. Double-Click Approve Dispatches At Most Once

    @MainActor
    func testDoubleClickApproveDispatchesAtMostOnce() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 440))
        let winBox = SharedLockedBox<CGWindowID?>(5001)
        let dispatchedKeys = SharedLockedBox<[String]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Send once on double-click")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed = await waitUntil { session.appSession.currentPendingReview != nil && hud.isVisible }
        XCTAssertTrue(armed)
        let reviewID = try! XCTUnwrap(session.appSession.currentPendingReview?.id)

        // Rapid double-click Approve (both via session API and HUD button) -> first claims, second rejected!
        let firstApproved = session.approvePendingReview(reviewID: reviewID, source: "hud_approve")
        let secondApproved = session.approvePendingReview(reviewID: reviewID, source: "hud_approve")
        let thirdViaHUD = hud.triggerApproveButtonForTesting()

        XCTAssertTrue(firstApproved)
        XCTAssertFalse(secondApproved, "Second Approve click for same reviewID must be rejected atomically")
        XCTAssertFalse(thirdViaHUD, "HUD must already be dismissed after first approval")

        let cont = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont)
        XCTAssertEqual(dispatchedKeys.value, ["cmd+shift+d"], "Approved action must dispatch strictly at-most-once")
    }

    // MARK: - 7. Confirm HUD Registers/Unregisters With SkydiveOwnWindowRegistry (Zero Takeover Collision)

    @MainActor
    func testConfirmHUDPanelContractsAndOwnWindowRegistryPreventPhysicalTakeover() {
        _ = NSApplication.shared
        let registry = SkydiveOwnWindowRegistry()
        let monitor = PhysicalInputMonitor(ownWindowRegistry: registry)
        let state = AppState()
        let guardCoord = SystemCursorVisibilityGuard(operations: .init())
        var takeoverCount = 0

        let cursorController = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            ownWindowRegistry: registry,
            windowNumberAtPointProvider: { _ in 0 },
            cursorLocationProvider: { CGPoint(x: 200, y: 200) },
            warpHardwareCursor: { _ in },
            onPhysicalTakeover: { takeoverCount += 1 }
        )
        defer { cursorController.forceCleanupForTermination() }

        state.agentCursorTarget = CGPoint(x: 640, y: 400)
        state.agentCursorVisible = true

        let hud = ConfirmReviewHUDController(config: .shared, ownWindowRegistry: registry)
        defer { hud.dismiss() }

        // Verify non-activating Liquid Glass dual-layer panel invariants.
        let ringPanel = hud.ringPanelForTesting
        let pillPanel = hud.pillPanelForTesting
        XCTAssertTrue(ringPanel.ignoresMouseEvents, "ConfirmTargetRingPanel must be 100% click-through")
        XCTAssertTrue(ringPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(ringPanel.canBecomeKey)
        XCTAssertFalse(ringPanel.canBecomeMain)
        XCTAssertTrue(pillPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(pillPanel.ignoresMouseEvents)
        XCTAssertFalse(pillPanel.canBecomeKey, "ConfirmActionPillPanel must never steal key focus from target app")
        XCTAssertFalse(pillPanel.canBecomeMain)

        // Present Hard Approval HUD and verify pill windowNumber + CG screen rect are registered (ring is NOT).
        let review = SkydiveAppSession.PendingConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 640, y: 400),
            startedAtMonotonic: ProcessInfo.processInfo.systemUptime,
            mode: .hardApproval,
            actionSummary: "发送邮件 (⌘⇧D)",
            targetBundleID: "com.apple.mail",
            targetWindowID: 99
        )
        hud.present(review: review, onApprove: { _, _ in }, onCancel: { _, _ in })

        XCTAssertTrue(hud.isVisible)
        let pillWinNum = pillPanel.windowNumber
        XCTAssertGreaterThan(pillWinNum, 0)
        XCTAssertTrue(registry.contains(windowNumber: pillWinNum), "Visible ConfirmActionPillPanel must register its windowNumber")
        XCTAssertFalse(registry.contains(windowNumber: ringPanel.windowNumber), "Click-through ring panel must NOT register in ownWindowRegistry")

        let pillRectCG = try! XCTUnwrap(hud.registeredPillRectCGForTesting)
        let pillCenterCG = CGPoint(x: pillRectCG.midX, y: pillRectCG.midY)
        XCTAssertTrue(registry.contains(cgPoint: pillCenterCG), "Visible ConfirmActionPillPanel CG rect must be registered")

        // Clicking Approve/Cancel locally OR hovering globally (windowNumber == 0) over the pill MUST NOT trigger physical takeover!
        XCTAssertFalse(
            cursorController.handleObservedLocalMouseEvent(
                at: pillCenterCG,
                isMouseButtonDown: true,
                isSyntheticEvent: false,
                windowNumber: pillWinNum
            )
        )
        XCTAssertFalse(
            cursorController.handleObservedGlobalMouseEvent(
                at: pillCenterCG,
                isMouseButtonDown: false,
                isSyntheticEvent: false,
                deltaX: 35,
                deltaY: 0,
                windowNumber: 0
            )
        )
        XCTAssertEqual(takeoverCount, 0)
        XCTAssertFalse(monitor.isInterrupted())

        // Dismiss MUST unregister both windowNumber and CG rect immediately!
        hud.dismiss()
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(registry.contains(windowNumber: pillWinNum))
        XCTAssertFalse(registry.contains(cgPoint: pillCenterCG))

        // Verify Dock & display edge clamping on a non-1.0 2560x1440 visibleFrame (Dock reserving bottom 70pt).
        let visibleFrame = CGRect(x: 0, y: 70, width: 2560, height: 1345)
        let nearTop = ConfirmReviewHUDLayout.pillPanelFrame(
            anchorAppKitPoint: CGPoint(x: 2540, y: 1405),
            pillSize: CGSize(width: 340, height: 46),
            visibleFrame: visibleFrame
        )
        XCTAssertGreaterThanOrEqual(nearTop.minX, visibleFrame.minX)
        XCTAssertLessThanOrEqual(nearTop.maxX, visibleFrame.maxX)
        XCTAssertGreaterThanOrEqual(nearTop.minY, visibleFrame.minY, "Pill must stay clamped above macOS Dock")
        XCTAssertLessThanOrEqual(nearTop.maxY, visibleFrame.maxY, "Pill must stay inside display bounds")
    }

    // MARK: - 8. Enterprise Guardrail OFF vs ON Negative Controls & <=15ms AX Budget

    func testEnterpriseGuardrailOffHasZeroInterceptionAndOnGuardsOnlyVerifiedHighRiskActions() async {
        // Verify EnvConfig default is OFF.
        XCTAssertFalse(EnvConfig(values: [:]).enterpriseGuardrailEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_ENTERPRISE_GUARDRAIL": "0"]).enterpriseGuardrailEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_ENTERPRISE_GUARDRAIL": "false"]).enterpriseGuardrailEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_ENTERPRISE_GUARDRAIL": "1"]).enterpriseGuardrailEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_ENTERPRISE_GUARDRAIL": "true"]).enterpriseGuardrailEnabled)

        let axSendHit = ActionSafetyAXHit(role: "AXButton", title: "发送")
        let policyOff = ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: false,
            axElementLookup: { _ in axSendHit }
        )

        let mailSendCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+shift+d")
        let outlookSendCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "opt+s")
        let cmdReturnCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+return")
        let finderDeleteCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+backspace")
        let finderEmptyTrashCmd = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+shift+backspace")
        let leftClickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)

        // 8a. Enterprise Guardrail OFF = 0 interception on ALL actions!
        for ctx in [
            ActionSafetyEvaluationContext(command: mailSendCmd, frontmostBundleID: "com.apple.mail", frontmostAppName: "Mail"),
            ActionSafetyEvaluationContext(command: outlookSendCmd, frontmostBundleID: "com.microsoft.outlook", frontmostAppName: "Outlook"),
            ActionSafetyEvaluationContext(command: cmdReturnCmd, frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Teams"),
            ActionSafetyEvaluationContext(command: finderDeleteCmd, frontmostBundleID: "com.apple.finder", frontmostAppName: "Finder"),
            ActionSafetyEvaluationContext(command: leftClickCmd, frontmostBundleID: "com.apple.Safari", screenPoint: CGPoint(x: 400, y: 300)),
        ] {
            let decision = await policyOff.evaluate(context: ctx)
            XCTAssertEqual(decision, .allow, "Guardrail OFF must have 0 interception")
        }

        // 8b. Enterprise Guardrail ON = 0 false triggers on 2048 arrows, ink strokes, scroll, window nav, Spotlight Return!
        let policyOn = ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: true,
            axElementLookup: { _ in ActionSafetyAXHit(role: "AXGroup", title: "发送") } // generic container must NOT trigger!
        )

        let exemptContexts: [ActionSafetyEvaluationContext] = [
            // 2048 arrow keys
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "up"), frontmostBundleID: "com.apple.Safari"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "down"), frontmostBundleID: "com.apple.Safari"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "left"), frontmostBundleID: "com.apple.Safari"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "right"), frontmostBundleID: "com.apple.Safari"),
            // Desktop & canvas ink strokes
            ActionSafetyEvaluationContext(
                command: SkydiveAppEvent.Command(
                    kind: .ink,
                    ink: SkydiveAppEvent.Ink(tool: .pen, gesture: .down, points: [SkydiveAppEvent.Point(x: 100, y: 100)])
                ),
                frontmostBundleID: "com.apple.finder"
            ),
            ActionSafetyEvaluationContext(
                command: SkydiveAppEvent.Command(
                    kind: .ink,
                    ink: SkydiveAppEvent.Ink(tool: .text1, gesture: .text, points: [SkydiveAppEvent.Point(x: 200, y: 200)], text: "Hello")
                ),
                frontmostBundleID: "com.apple.mail"
            ),
            // Scrolling & window navigation
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .scroll, scrollDY: -120), frontmostBundleID: "com.apple.mail"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "mission_control"), frontmostBundleID: "com.apple.finder"),
            // Spotlight Return (both Spotlight & macOS 27.3 com.apple.campo & isSpotlightActive flag)
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "return"), frontmostBundleID: "com.apple.Spotlight"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "return"), frontmostBundleID: "com.apple.campo"),
            ActionSafetyEvaluationContext(command: SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+return"), frontmostBundleID: "com.apple.mail", isSpotlightActive: true),
            // Generic container AXGroup (even if title says "发送") must fail cleanly to .allow!
            ActionSafetyEvaluationContext(command: leftClickCmd, frontmostBundleID: "com.apple.Safari", screenPoint: CGPoint(x: 500, y: 400)),
        ]
        for ctx in exemptContexts {
            let decision = await policyOn.evaluate(context: ctx)
            XCTAssertEqual(decision, .allow, "Exempt action \(ctx.command.kind.rawValue) must NEVER trigger Guardrail")
        }

        // 8c. Verified high-confidence irreversible hotkeys cleanly trigger `.requireHardApproval`!
        let requiredHotkeyCases: [(ActionSafetyEvaluationContext, String)] = [
            (ActionSafetyEvaluationContext(command: mailSendCmd, frontmostBundleID: "com.apple.mail", frontmostAppName: "Mail"), "mail_send_hotkey"),
            (ActionSafetyEvaluationContext(command: outlookSendCmd, frontmostBundleID: "com.microsoft.outlook", frontmostAppName: "Outlook"), "outlook_send_hotkey"),
            (ActionSafetyEvaluationContext(command: cmdReturnCmd, frontmostBundleID: "com.apple.mail", frontmostAppName: "Mail"), "comms_cmd_return_send"),
            (ActionSafetyEvaluationContext(command: cmdReturnCmd, frontmostBundleID: "com.microsoft.outlook", frontmostAppName: "Outlook"), "comms_cmd_return_send"),
            (ActionSafetyEvaluationContext(command: cmdReturnCmd, frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Teams"), "comms_cmd_return_send"),
            (ActionSafetyEvaluationContext(command: cmdReturnCmd, frontmostBundleID: "com.tinyspeck.slackmacgap", frontmostAppName: "Slack"), "comms_cmd_return_send"),
            (ActionSafetyEvaluationContext(command: finderDeleteCmd, frontmostBundleID: "com.apple.finder", frontmostAppName: "Finder"), "finder_delete_hotkey"),
            (ActionSafetyEvaluationContext(command: finderEmptyTrashCmd, frontmostBundleID: "com.apple.finder", frontmostAppName: "Finder"), "finder_empty_trash_hotkey"),
        ]
        for (ctx, expectedRuleID) in requiredHotkeyCases {
            let decision = await policyOn.evaluate(context: ctx)
            if case .requireHardApproval(let req) = decision {
                XCTAssertEqual(req.ruleID, expectedRuleID)
            } else {
                XCTFail("Expected .requireHardApproval(\(expectedRuleID)) for \(ctx.command.keyToken ?? "") in \(ctx.frontmostBundleID ?? ""), got \(decision)")
            }
        }

        // 8d. Verified AXButton allowlist matching (including payment high-trust boundary flag).
        for verb in ["发送", "删除", "支付", "确认付款", "Send", "Delete", "Pay", "Purchase", "Submit"] {
            let hit = ActionSafetyAXHit(role: "AXButton", title: verb)
            let decision = ActionSafetyPolicy.classifyAXButtonHit(hit)
            if case .requireHardApproval(let req) = decision {
                XCTAssertEqual(req.ruleID, "ax_high_risk_button")
                let expectedPayment = ["支付", "确认付款", "pay", "purchase"].contains(verb.lowercased())
                XCTAssertEqual(req.isPaymentOrHighTrustBoundary, expectedPayment)
            } else {
                XCTFail("AXButton '\(verb)' should trigger .requireHardApproval")
            }
        }
        // Benign button titles must stay `.allow`.
        XCTAssertEqual(ActionSafetyPolicy.classifyAXButtonHit(ActionSafetyAXHit(role: "AXButton", title: "Cancel")), .allow)
        XCTAssertEqual(ActionSafetyPolicy.classifyAXButtonHit(ActionSafetyAXHit(role: "AXButton", title: "Next")), .allow)

        // 8e. Slow AX lookup (>15ms) fails cleanly to `.allow` within budget without stalling!
        let slowAXPolicy = ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: true,
            axTimeoutMs: 15.0,
            axElementLookup: { _ in
                Thread.sleep(forTimeInterval: 0.15) // 150ms hang simulated
                return ActionSafetyAXHit(role: "AXButton", title: "Send")
            }
        )
        let start = CFAbsoluteTimeGetCurrent()
        let slowDecision = await slowAXPolicy.evaluate(
            context: ActionSafetyEvaluationContext(
                command: leftClickCmd,
                frontmostBundleID: "com.apple.Safari",
                screenPoint: CGPoint(x: 600, y: 400)
            )
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertEqual(slowDecision, .allow, "Timed-out AX probe must fail cleanly to .allow")
        XCTAssertLessThan(elapsedMs, 90.0, "AX probe must respect <=15ms budget and never stall for 150ms (took \(elapsedMs)ms)")
    }

    @MainActor
    func testFinderCmdDeleteTriggersHardApprovalEndToEndAndReviewEscapeDoesNotFireDoubleEscape() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 450))
        let winBox = SharedLockedBox<CGWindowID?>(6001)
        let dispatchedKeys = SharedLockedBox<[String]>([])

        let (session, transport, state, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        var doubleEscapeCount = 0
        var interruptCount = 0
        state.onDoubleEscape = { doubleEscapeCount += 1 }
        state.onInterrupt = { interruptCount += 1 }

        session.submitTextPrompt("Delete selected file in Finder")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+backspace\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed = await waitUntil { session.appSession.currentPendingReview?.mode == .hardApproval && hud.isVisible }
        XCTAssertTrue(armed, "Finder Cmd+Backspace must trigger Hard Approval when Enterprise Guardrail is ON")

        // Consuming Escape via the review key interceptor cancels ONLY the review and never fires Double-Escape/Interrupt.
        let consumed = state.reviewKeyInterceptor.handleKeyDown(
            keyCode: ConfirmReviewKeyPolicy.escapeKeyCode,
            flags: [],
            isAutoRepeat: false,
            isSynthetic: false
        )
        XCTAssertTrue(consumed)

        let cancelled = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .cancelled(source: "hotkey_escape"))
        XCTAssertTrue(dispatchedKeys.value.isEmpty)
        XCTAssertEqual(doubleEscapeCount, 0)
        XCTAssertEqual(interruptCount, 0)
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
    }

    // MARK: - 9. Round-1 Review Hardening Negative Controls

    @MainActor
    func testStaleOrInactiveOnConfirmLeavesZeroPendingApprovalBlockerAndNoReview() async throws {
        let frontBox = SharedLockedBox(AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 501))
        let winBox = SharedLockedBox<CGWindowID?>(7001)
        let (session, _, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: false,
            frontmostBox: frontBox,
            windowIDBox: winBox
        )
        defer {
            PhysicalInputMonitor.shared.reset()
            session.interrupt(playCue: false)
        }

        // 1. Inactive turn (`hasActiveTurn == false`, not standalone) -> must skip cleanly with 0 zombie blocker.
        let msgInactive = try await session.commandExecutor.delegates.onConfirm?(500, CGPoint(x: 400, y: 300))
        XCTAssertEqual(msgInactive, "Confirm skipped (turn inactive or interrupted).")
        XCTAssertNil(session.appSession.currentPendingReview)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        XCTAssertFalse(hud.isVisible)

        // 2. Cancelled task during an active turn -> must skip cleanly with 0 zombie blocker.
        session.submitTextPrompt("Start turn")
        let activeTask = Task { () -> String? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try? await session.commandExecutor.delegates.onConfirm?(500, CGPoint(x: 400, y: 300))
        }
        let cancelledMsg = await activeTask.value
        XCTAssertEqual(cancelledMsg, "Confirm skipped (turn inactive or interrupted).")
        XCTAssertNil(session.appSession.currentPendingReview)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        XCTAssertFalse(hud.isVisible)

        // 3. Physical interrupt active -> must skip cleanly with 0 zombie blocker.
        PhysicalInputMonitor.shared.recordPhysicalConflict("user moved mouse")
        let interruptedMsg = try await session.commandExecutor.delegates.onConfirm?(500, CGPoint(x: 400, y: 300))
        XCTAssertEqual(interruptedMsg, "Confirm skipped (turn inactive or interrupted).")
        XCTAssertNil(session.appSession.currentPendingReview)
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
        PhysicalInputMonitor.shared.reset()
    }

    func testAXProbeUsesPerPIDWithoutMutatingSystemWideRestoresFallbackTimeoutAndCapsConcurrency() async {
        let systemWide = AXUIElementCreateSystemWide()

        // 1. Non-frontmost visible window owner PID at (x, y) is probed instead of frontmost PID (systemWide untouched)!
        let frontPID: pid_t = getpid()
        let bgWindowOwnerPID: pid_t = frontPID + 1000
        var probedElementPIDs: [pid_t] = []
        var timeoutCallsPID: [(isSystemWide: Bool, timeout: Float)] = []
        let dummyChild = AXUIElementCreateApplication(bgWindowOwnerPID)
        let pidHit = ActionSafetyPolicy.liveAXHitAtPoint(
            CGPoint(x: 200, y: 200),
            pid: frontPID,
            timeoutSeconds: 0.015,
            resolveWindowOwnerPIDAtPoint: { _ in bgWindowOwnerPID },
            isTrusted: { true },
            setMessagingTimeout: { elem, timeout in
                timeoutCallsPID.append((CFEqual(elem, systemWide), timeout))
                return .success
            },
            copyElementAtPosition: { root, _, _ in
                var rootPID: pid_t = 0
                AXUIElementGetPid(root, &rootPID)
                probedElementPIDs.append(rootPID)
                return dummyChild
            },
            readElementHit: { _ in ActionSafetyAXHit(role: "AXButton", title: "Send") }
        )
        XCTAssertEqual(pidHit?.title, "Send")
        XCTAssertEqual(probedElementPIDs, [bgWindowOwnerPID], "Click AX probe must target the topmost visible window owner PID at (x, y), not blindly the frontmost PID")
        XCTAssertFalse(
            timeoutCallsPID.contains(where: { $0.isSystemWide }),
            "Per-PID AX probe must never mutate global AXUIElementCreateSystemWide() timeout"
        )

        // 2. Fallback (no window owner PID & pid == nil): systemWide timeout MUST be restored to 0 via defer even on lookup failure!
        var timeoutCallsFallback: [(isSystemWide: Bool, timeout: Float)] = []
        let fallbackMiss = ActionSafetyPolicy.liveAXHitAtPoint(
            CGPoint(x: 200, y: 200),
            pid: nil,
            timeoutSeconds: 0.015,
            resolveWindowOwnerPIDAtPoint: { _ in nil },
            isTrusted: { true },
            setMessagingTimeout: { elem, timeout in
                timeoutCallsFallback.append((CFEqual(elem, systemWide), timeout))
                return .success
            },
            copyElementAtPosition: { _, _, _ in nil },
            readElementHit: { _ in ActionSafetyAXHit(role: "AXButton", title: "Send") }
        )
        XCTAssertNil(fallbackMiss)
        XCTAssertEqual(timeoutCallsFallback.count, 2)
        XCTAssertTrue(timeoutCallsFallback[0].isSystemWide && abs(timeoutCallsFallback[0].timeout - 0.015) < 0.0001)
        XCTAssertTrue(timeoutCallsFallback[1].isSystemWide && timeoutCallsFallback[1].timeout == 0.0)

        // 3. Concurrency cap (max 2 in-flight probes): 3rd probe fast-returns nil while 2 slow probes occupy slots.
        let entered = SharedLockedBox(0)
        let releaseGate = DispatchSemaphore(value: 0)
        let cappedPolicy = ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: true,
            axTimeoutMs: 20.0,
            axElementLookup: { _ in
                entered.mutate { $0 += 1 }
                _ = releaseGate.wait(timeout: .now() + .milliseconds(250))
                return ActionSafetyAXHit(role: "AXButton", title: "Send")
            }
        )

        async let p1 = cappedPolicy.probeAXHitWithBudget(at: CGPoint(x: 10, y: 10), pid: getpid())
        async let p2 = cappedPolicy.probeAXHitWithBudget(at: CGPoint(x: 20, y: 20), pid: getpid())
        let twoActive = await waitUntil(timeoutSeconds: 1.0) { entered.value == 2 }
        XCTAssertTrue(twoActive)

        let t0 = CFAbsoluteTimeGetCurrent()
        let p3 = await cappedPolicy.probeAXHitWithBudget(at: CGPoint(x: 30, y: 30), pid: getpid())
        let p3Ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertNil(p3, "3rd concurrent AX probe must fast-return nil when 2 probes are already in flight")
        XCTAssertLessThan(p3Ms, 15.0, "Saturated 3rd probe must fast-return immediately without waiting (took \(p3Ms)ms)")
        XCTAssertEqual(entered.value, 2, "3rd probe must not enter lookup while 2 probes are active")

        releaseGate.signal()
        releaseGate.signal()
        _ = await (p1, p2)

        // 4. Interactive window layer filtering: modal panel (layer = 8) above normal window (layer = 0)
        //    resolves modal owner PID, while negative desktop layers (< 0) and high system overlays are skipped.
        let rectDict = CGRect(x: 100, y: 100, width: 400, height: 300).dictionaryRepresentation as NSDictionary
        let highOverlayLayer = Int(CGWindowLevelForKey(.popUpMenuWindow)) + 50
        let mockWindows: [[String: Any]] = [
            // High system overlay above popUpMenuWindow -> must be skipped
            [kCGWindowOwnerPID as String: NSNumber(value: 9001), kCGWindowLayer as String: NSNumber(value: highOverlayLayer), kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowBounds as String: rectDict],
            // Negative desktop layer -> must be skipped
            [kCGWindowOwnerPID as String: NSNumber(value: 9002), kCGWindowLayer as String: NSNumber(value: -10), kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowBounds as String: rectDict],
            // Floating modal panel (NSModalPanelWindowLevel = 8) -> MUST resolve!
            [kCGWindowOwnerPID as String: NSNumber(value: 7777), kCGWindowLayer as String: NSNumber(value: 8), kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowBounds as String: rectDict],
            // Underlying normal window (layer = 0)
            [kCGWindowOwnerPID as String: NSNumber(value: 6666), kCGWindowLayer as String: NSNumber(value: 0), kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowBounds as String: rectDict],
        ]
        XCTAssertEqual(
            ActionSafetyPolicy.topmostWindowOwnerPID(at: CGPoint(x: 200, y: 200), inWindowList: mockWindows, excludingPID: 1),
            7777,
            "Floating modal window (layer = 8) above normal window (layer = 0) must resolve modal owner PID while skipping negative/high-overlay layers"
        )
        let desktopOnlyWindows: [[String: Any]] = [
            [kCGWindowOwnerPID as String: NSNumber(value: 9002), kCGWindowLayer as String: NSNumber(value: -10), kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowBounds as String: rectDict],
        ]
        XCTAssertNil(
            ActionSafetyPolicy.topmostWindowOwnerPID(at: CGPoint(x: 200, y: 200), inWindowList: desktopOnlyWindows, excludingPID: 1),
            "Negative desktop layers must be skipped"
        )
    }

    @MainActor
    func testCrossReviewLateFinalAndMismatchedVoiceIntentAreRejected() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 510))
        let winBox = SharedLockedBox<CGWindowID?>(7101)
        let dispatchedKeys = SharedLockedBox<[String]>([])
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 400, frameCount: 20)

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        // 1. Utterance started BEFORE the review appeared -> Final "确认删除" MUST NOT approve the newer review!
        session.submitTextPrompt("Delete item in Finder")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)

        // Speech onset happens BEFORE Finder Cmd+Backspace arms Hard Approval.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "pre-review-uid")
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+backspace\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed1 = await waitUntil { session.appSession.currentPendingReview?.mode == .hardApproval && hud.isVisible }
        XCTAssertTrue(armed1)
        let review1ID = try! XCTUnwrap(session.appSession.currentPendingReview?.id)

        session.dispatchEventForTesting(
            .userTranscript("确认删除", isFinal: true, utteranceMetrics: nearField, itemID: "pre-item"),
            telemetryUtteranceID: "pre-review-uid"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review1ID, "Utterance started BEFORE review appeared must NEVER approve it")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 2. Mismatched typed intent: "确认发送" (.send) MUST NOT approve Finder delete (.delete)!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "wrong-intent-uid")
        session.dispatchEventForTesting(
            .userTranscript("确认发送", isFinal: true, utteranceMetrics: nearField, itemID: "wrong-intent-item"),
            telemetryUtteranceID: "wrong-intent-uid"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review1ID, "'确认发送' must NEVER approve a Finder delete review")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 3. Utterance started while Review 1 was active -> Review 1 cancelled and Review 2 starts ->
        //    late Final from Review 1's utterance MUST NOT approve Review 2!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "stale-review1-uid")
        XCTAssertTrue(session.cancelPendingReview(reviewID: review1ID, source: "hud_cancel"))
        let cont1 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1)

        // Switch to Mail and arm Review 2 (`mail_send_hotkey`).
        frontBox.value = AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 511)
        winBox.value = 7102
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed2 = await waitUntil { session.appSession.currentPendingReview?.mode == .hardApproval && hud.isVisible }
        XCTAssertTrue(armed2)
        let review2ID = try! XCTUnwrap(session.appSession.currentPendingReview?.id)
        XCTAssertNotEqual(review2ID, review1ID)

        // Late Final from utterance started during Review 1 MUST NOT approve Review 2!
        session.dispatchEventForTesting(
            .userTranscript("确认发送", isFinal: true, utteranceMetrics: nearField, itemID: "stale-r1-item"),
            telemetryUtteranceID: "stale-review1-uid"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review2ID, "Late Final bound to Review 1 must NEVER approve Review 2")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // Mismatched intent: "确认删除" (.delete) MUST NOT approve Mail send (.send)!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "delete-on-mail-uid")
        session.dispatchEventForTesting(
            .userTranscript("确认删除", isFinal: true, utteranceMetrics: nearField, itemID: "del-mail-item"),
            telemetryUtteranceID: "delete-on-mail-uid"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review2ID, "'确认删除' must NEVER approve an email send review")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // Late Final with a non-empty UID missing from onset map MUST fail closed (never borrow a newer utterance's onset!).
        session.dispatchEventForTesting(.speechStarted) // anonymous onset bound to review2ID
        session.dispatchEventForTesting(
            .userTranscript("确认发送", isFinal: true, utteranceMetrics: nearField, itemID: "missing-uid-item"),
            telemetryUtteranceID: "unknown-nonempty-uid"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review2ID, "Non-empty missing UID must fail closed and NEVER borrow the latest speech onset")
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // 4. Payment / high-trust boundary rejects generic single-word voice approval ("确认" / "approve").
        let paymentReview = SkydiveAppSession.PendingConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 400),
            startedAtMonotonic: 100.0,
            mode: .hardApproval,
            ruleID: "ax_high_risk_button",
            actionSummary: "点击「支付」",
            axLabelBestEffort: "支付",
            isPaymentOrHighTrustBoundary: true
        )
        XCTAssertFalse(ActionReviewVoiceMatcher.isIntentCompatible(.genericConfirm, with: paymentReview))
        XCTAssertFalse(ActionReviewVoiceMatcher.isIntentCompatible(.send, with: paymentReview))
    }

    @MainActor
    func testPartialCancelRevokesReviewWhilePreservingCompoundCorrectionFinalForSteering() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 520))
        let winBox = SharedLockedBox<CGWindowID?>(7201)
        let dispatchedKeys = SharedLockedBox<[String]>([])
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 520, frameCount: 26)

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys,
            hardApprovalDurationMs: 10_000.0
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Send email now")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        session.dispatchEventForTesting(.responseDone)

        let armed = await waitUntil { session.appSession.currentPendingReview?.mode == .hardApproval && hud.isVisible }
        XCTAssertTrue(armed)

        // Partial "别发" immediately revokes the pending review without resolving/swallowing the utterance UID.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "corr-uid-1")
        session.dispatchEventForTesting(
            .userTranscript("别发", isFinal: false, utteranceMetrics: nearField, itemID: "corr-item-1"),
            telemetryUtteranceID: "corr-uid-1"
        )

        let reviewCancelled = await waitUntil { session.appSession.currentPendingReview == nil && !hud.isVisible }
        XCTAssertTrue(reviewCancelled, "Partial '别发' must cancel the pending review immediately")
        XCTAssertEqual(session.appSession.latestReviewOutcome?.resolution, .cancelled(source: "partial_voice_cancel"))
        XCTAssertTrue(dispatchedKeys.value.isEmpty)

        // Full compound Final arrives on the SAME UID/itemID -> MUST NOT be swallowed; must reach the model via steering!
        session.dispatchEventForTesting(
            .userTranscript("别发，改成明天下午再发", isFinal: true, utteranceMetrics: nearField, itemID: "corr-item-1"),
            telemetryUtteranceID: "corr-uid-1"
        )

        let steered = await waitUntil(timeoutSeconds: 3.0) {
            let texts = await transport.userTexts.map(\.text)
            return texts.contains(where: { $0.contains("别发，改成明天下午再发") })
        }
        XCTAssertTrue(steered, "Compound correction Final after partial review cancel must flow into steering and NEVER be swallowed")
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Cancelled send must never execute")
        XCTAssertFalse(session.executionPermit.hasBlocker(.voiceCorrection), "Voice hold must be released cleanly after Final")
        XCTAssertFalse(session.executionPermit.hasBlocker(.pendingApproval))
    }

    @MainActor
    func testCmdReturnAndEscapeAutoRepeatsAreSwallowedUntilKeyUpAndResetDoubleEscape() {
        let box = ConfirmReviewKeyInterceptorBox(safetyTimeoutSeconds: 1.5)
        let actions = SharedLockedBox<[ConfirmReviewKeyAction]>([])
        let reviewID = UUID()
        let escapeResetCount = SharedLockedBox(0)
        box.setOnConsumedEscape { escapeResetCount.mutate { $0 += 1 } }

        // 1. Sustained Cmd+Return hold (>1.5s) stays swallowed indefinitely via deadline refresh until keyUp!
        box.setActiveReview(id: reviewID, mode: .hardApproval) { action in
            actions.mutate { $0.append(action) }
        }
        XCTAssertTrue(
            box.handleKeyDown(keyCode: 36, flags: .maskCommand, isAutoRepeat: false, isSynthetic: false, now: 100.0),
            "Initial Cmd+Return must be consumed"
        )
        for t in [100.3, 100.7, 101.2, 101.8, 102.4] {
            XCTAssertTrue(
                box.handleKeyDown(keyCode: 36, flags: .maskCommand, isAutoRepeat: true, isSynthetic: false, now: t),
                "Sustained auto-repeat Cmd+Return at t=\(t) (>1.5s hold) must remain swallowed until keyUp"
            )
        }
        // Matching keyUp clears latch immediately (and swallows the orphaned keyUp).
        XCTAssertTrue(box.handleKeyUp(keyCode: 36, isSynthetic: false, now: 102.5))
        // Subsequent fresh Cmd+Return (no active review) passes through normally!
        XCTAssertFalse(box.handleKeyDown(keyCode: 36, flags: .maskCommand, isAutoRepeat: false, isSynthetic: false, now: 102.6))

        // 2. Escape: lost keyUp recovers after >1.5s silence, AND fresh non-repeat keyDown always passes through!
        let reviewID2 = UUID()
        box.setActiveReview(id: reviewID2, mode: .hardApproval) { action in
            actions.mutate { $0.append(action) }
        }
        XCTAssertTrue(box.handleKeyDown(keyCode: 53, flags: [], isAutoRepeat: false, isSynthetic: false, now: 200.0))
        XCTAssertEqual(escapeResetCount.value, 1)
        XCTAssertTrue(box.handleKeyDown(keyCode: 53, flags: [], isAutoRepeat: true, isSynthetic: false, now: 200.4))
        // Silence > 1.5s (200.4 -> 202.1) expires lost-keyUp safety deadline cleanly.
        XCTAssertFalse(box.handleKeyDown(keyCode: 53, flags: [], isAutoRepeat: true, isSynthetic: false, now: 202.1))
        // Fresh non-repeat keyDown passes through cleanly even immediately after a consumed press if keyUp was dropped.
        let reviewID3 = UUID()
        box.setActiveReview(id: reviewID3, mode: .hardApproval) { action in
            actions.mutate { $0.append(action) }
        }
        XCTAssertTrue(box.handleKeyDown(keyCode: 36, flags: .maskCommand, isAutoRepeat: false, isSynthetic: false, now: 300.0))
        XCTAssertFalse(box.handleKeyDown(keyCode: 36, flags: .maskCommand, isAutoRepeat: false, isSynthetic: false, now: 300.2))

        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(actions.value.count, 3, "Only initial presses (never auto-repeats) may dispatch callbacks")
    }

    @MainActor
    func testSameWindowAXDriftAndNilWindowIDBlockExecutionWithSeparateTelemetryAndAllowlist() async throws {
        // 1. Explicit allowlist rejects arbitrary/unknown approval sources on Hard Approval.
        let appSession = SkydiveAppSession()
        let rev = try appSession.startConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 400),
            mode: .hardApproval,
            turnEpoch: 1,
            targetBundleID: "com.apple.Safari",
            targetWindowID: 9001,
            nowMonotonic: 100.0
        )
        for badSource in ["user", "late_click", "custom_bypass", "hud_continue", "hotkey_tab"] {
            XCTAssertEqual(
                appSession.claimApprovedReview(
                    expectedReviewID: rev.id,
                    source: badSource,
                    expectedTurnEpoch: 1,
                    currentTargetBundleID: "com.apple.Safari",
                    currentTargetWindowID: 9001,
                    verifyTargetSnapshot: true,
                    nowMonotonic: 100.2
                ),
                .rejected(reason: "non_explicit_approval_source"),
                "Allowlist must reject unapproved source '\(badSource)'"
            )
        }
        // Nil windowID is NEVER a wildcard pass!
        let nilWinRev = try appSession.startConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 500, y: 400),
            mode: .hardApproval,
            turnEpoch: 1,
            targetBundleID: "com.apple.Safari",
            targetWindowID: nil,
            nowMonotonic: 110.0
        )
        XCTAssertFalse(nilWinRev.matchesTarget(bundleID: "com.apple.Safari", windowID: 9001))
        XCTAssertFalse(nilWinRev.matchesTarget(bundleID: "com.apple.Safari", windowID: nil))

        // 2. End-to-end nil windowID blocked fail-closed (0 execution).
        let frontBox = SharedLockedBox(AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 530))
        let winBox = SharedLockedBox<CGWindowID?>(nil)
        let dispatchedKeys = SharedLockedBox<[String]>([])
        let (nilWinSession, nilWinTransport, _, _, nilWinHUD) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedKeys: dispatchedKeys
        )
        defer { nilWinSession.interrupt(playCue: false) }

        nilWinSession.submitTextPrompt("Send mail with unverifiable window")
        let sentNil = await waitUntil { await nilWinTransport.userTexts.count == 1 }
        XCTAssertTrue(sentNil)
        nilWinSession.dispatchEventForTesting(.responseCreated)
        nilWinSession.dispatchEventForTesting(.assistantTextDelta("press cmd+shift+d\n"))
        nilWinSession.dispatchEventForTesting(.responseDone)

        let contNil = await waitUntil { await nilWinTransport.userTexts.count == 2 }
        XCTAssertTrue(contNil)
        XCTAssertTrue(dispatchedKeys.value.isEmpty, "Nil frontmost windowID must fail closed with 0 execution")
        XCTAssertFalse(nilWinHUD.isVisible)

        // 3. Same-window AX target drift: button at (500,300) changes from AXButton "Send" to AXButton "Cancel"
        //    AFTER approval -> execution MUST be blocked and Tier-2 must report `Approval: approved / Execution: blocked / Reason: target_changed`!
        let axHitBox = SharedLockedBox<ActionSafetyAXHit?>(ActionSafetyAXHit(role: "AXButton", title: "Send"))
        let safariFront = SharedLockedBox(AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 531))
        let safariWin = SharedLockedBox<CGWindowID?>(8888)
        let dispatchedClicks = SharedLockedBox<[CGPoint]>([])

        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-review-drift-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: telemetryURL) }
        let driftTelemetry = TelemetryLogger(
            enabledOverride: true,
            eventsFileURL: telemetryURL,
            asyncIOOverride: false
        )

        let (axSession, axTransport, _, _, axHUD) = makeIsolatedSession(
            enterpriseGuardrail: true,
            frontmostBox: safariFront,
            windowIDBox: safariWin,
            dispatchedClicks: dispatchedClicks,
            axLookup: { _ in axHitBox.value },
            hardApprovalDurationMs: 10_000.0,
            telemetry: driftTelemetry
        )
        defer { axSession.interrupt(playCue: false) }

        axSession.submitTextPrompt("Click Send button in web app")
        let sentAX = await waitUntil { await axTransport.userTexts.count == 1 }
        XCTAssertTrue(sentAX)
        axSession.dispatchEventForTesting(.responseCreated)
        axSession.dispatchEventForTesting(.assistantTextDelta("move 500,300\nclick left\n"))
        axSession.dispatchEventForTesting(.responseDone)

        let armedAX = await waitUntil { axSession.appSession.currentPendingReview?.mode == .hardApproval && axHUD.isVisible }
        XCTAssertTrue(armedAX)
        let axReviewID = try XCTUnwrap(axSession.appSession.currentPendingReview?.id)

        // Same app & same windowID (8888), but DOM shifted so (500,300) now points at a different control!
        axHitBox.value = ActionSafetyAXHit(role: "AXButton", title: "Cancel")
        XCTAssertTrue(axSession.approvePendingReview(reviewID: axReviewID, source: "hud_approve"))

        let contAX = await waitUntil { await axTransport.userTexts.count == 2 }
        XCTAssertTrue(contAX)
        XCTAssertTrue(dispatchedClicks.value.isEmpty, "Same-window AX target drift after approval MUST block click execution")

        let axContinuationHeader = await axTransport.userTexts[1].text
        XCTAssertTrue(
            axContinuationHeader.contains("[Action review] Approval: approved / Execution: blocked / Reason: target_changed"),
            "Tier-2 must separate approval from blocked execution: \(axContinuationHeader)"
        )
        let rawTelemetry = (try? String(contentsOf: telemetryURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(rawTelemetry.contains("action_review.approved_but_blocked"), "Must log action_review.approved_but_blocked telemetry")
        XCTAssertFalse(rawTelemetry.contains("action_review.approved_dispatched"), "Must NEVER log action_review.approved_dispatched when execution is blocked")
    }

    @MainActor
    func testLateSSECommandInSameGenerationAfterSoftReviewElapsedIsBlocked() async {
        let frontBox = SharedLockedBox(AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 540))
        let winBox = SharedLockedBox<CGWindowID?>(7401)
        let dispatchedClicks = SharedLockedBox<[CGPoint]>([])

        let (session, transport, _, _, hud) = makeIsolatedSession(
            enterpriseGuardrail: false,
            frontmostBox: frontBox,
            windowIDBox: winBox,
            dispatchedClicks: dispatchedClicks
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Review target before clicking")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)

        // Stream chunk 1: `confirm 80 500,300` (WITHOUT responseDone yet!).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm 80 500,300\n"))

        // Wait until the 80ms Soft Review countdown fully elapses and clears `currentPendingReview`!
        let elapsed = await waitUntil(timeoutSeconds: 2.0) {
            session.appSession.latestReviewOutcome?.resolution == .approved(source: "soft_pacing_elapsed")
                && session.appSession.currentPendingReview == nil
                && !hud.isVisible
        }
        XCTAssertTrue(elapsed, "Soft review countdown should elapse cleanly before late SSE chunk arrives")

        // Stream chunk 2 in the SAME response generation: late `click left` arrives after countdown elapsed!
        session.dispatchEventForTesting(.assistantTextDelta("click left\n"))
        session.dispatchEventForTesting(.responseDone)

        let cont = await waitUntil(timeoutSeconds: 3.0) { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont)
        XCTAssertTrue(
            dispatchedClicks.value.isEmpty,
            "Late SSE click in the SAME responseGeneration after Soft Review elapsed MUST be blocked until fresh screenshot"
        )
    }

    @MainActor
    func testConfirmHUDResyncsWidthAndOwnWindowRegistryOnPresentAndUpdateAXLabel() {
        _ = NSApplication.shared
        let registry = SkydiveOwnWindowRegistry()
        let hud = ConfirmReviewHUDController(config: .shared, ownWindowRegistry: registry)
        defer { hud.dismiss() }

        let review = SkydiveAppSession.PendingConfirmReview(
            durationMs: 5000,
            screenPoint: CGPoint(x: 640, y: 400),
            startedAtMonotonic: ProcessInfo.processInfo.systemUptime,
            mode: .hardApproval,
            actionSummary: "点击高风险操作按钮",
            targetBundleID: "com.apple.Safari",
            targetWindowID: 999,
            isPaymentOrHighTrustBoundary: true
        )
        hud.present(review: review, onApprove: { _, _ in }, onCancel: { _, _ in })
        hud.updateAXLabel("确认付款并提交订单", for: review.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let pillFrame = hud.pillPanelForTesting.frame
        let registeredRect = try! XCTUnwrap(hud.registeredPillRectCGForTesting)
        XCTAssertGreaterThan(pillFrame.width, ConfirmReviewHUDLayout.pillMinWidth)
        XCTAssertEqual(
            registeredRect.width,
            ConfirmReviewHUDLayout.visiblePillRectAppKit(forPanelFrame: pillFrame).width,
            accuracy: 1.5,
            "SkydiveOwnWindowRegistry CG rect must stay synced to full pill width after post-layout resync"
        )
    }
}
