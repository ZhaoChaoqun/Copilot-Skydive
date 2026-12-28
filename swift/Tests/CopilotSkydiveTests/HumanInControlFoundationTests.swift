import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class HumanInControlFoundationTests: XCTestCase {

    // MARK: - 1. Complete Synthetic Event Tagging (`postScroll` & `postUnicodeChunk`)

    func testScrollAndUnicodeChunkCGEventsCarrySyntheticEventUserData() throws {
        // Positive controls: VirtualInput event factories MUST stamp `syntheticEventUserData`.
        let scrollEvent = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: -120, dx: 40))
        XCTAssertEqual(
            scrollEvent.getIntegerValueField(.eventSourceUserData),
            VirtualInput.syntheticEventUserData,
            "postScroll CGEvent must carry VirtualInput.syntheticEventUserData"
        )
        XCTAssertEqual(scrollEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 120)
        XCTAssertEqual(scrollEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -40)

        let unicodeUnits = Array("Hello Skydive 你好".utf16)
        let unicodePair = try XCTUnwrap(VirtualInput.makeUnicodeChunkEvents(unicodeUnits))
        XCTAssertEqual(
            unicodePair.down.getIntegerValueField(.eventSourceUserData),
            VirtualInput.syntheticEventUserData,
            "postUnicodeChunk keyDown CGEvent must carry VirtualInput.syntheticEventUserData"
        )
        XCTAssertEqual(
            unicodePair.up.getIntegerValueField(.eventSourceUserData),
            VirtualInput.syntheticEventUserData,
            "postUnicodeChunk keyUp CGEvent must carry VirtualInput.syntheticEventUserData"
        )
        XCTAssertNil(VirtualInput.makeUnicodeChunkEvents([]))

        // Negative controls: raw OS/hardware events do NOT carry our synthetic marker.
        let rawScroll = try XCTUnwrap(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 10, wheel2: 0, wheel3: 0)
        )
        XCTAssertNotEqual(
            rawScroll.getIntegerValueField(.eventSourceUserData),
            VirtualInput.syntheticEventUserData
        )
        let rawKeyDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        XCTAssertNotEqual(
            rawKeyDown.getIntegerValueField(.eventSourceUserData),
            VirtualInput.syntheticEventUserData
        )
    }

    // MARK: - 2. Orthogonal `ExecutionPermit` Blockers & Zero-Deadlock Concurrency

    @MainActor
    func testExecutionPermitOrthogonalBlockersNeverClearEachOther() async {
        func checkDispatchResult(_ permit: ExecutionPermit, commit: Bool) -> Result<Bool, DesktopControlError> {
            ExecutionPermit.$current.withValue(permit) {
                do {
                    try ExecutionPermit.checkDispatch(commit: commit)
                    return .success(true)
                } catch let err as DesktopControlError {
                    return .failure(err)
                } catch {
                    return .failure(.executionFailed(error.localizedDescription))
                }
            }
        }

        let permit = ExecutionPermit()
        XCTAssertTrue(permit.activeBlockers.isEmpty)
        XCTAssertFalse(permit.isBlocked)
        XCTAssertFalse(permit.isHeld)

        // 1. `.voiceCorrection` via `hold()` preserves PR-C commit-only barrier semantics.
        permit.hold()
        XCTAssertEqual(permit.activeBlockers, [.voiceCorrection])
        XCTAssertTrue(permit.isHeld)
        XCTAssertFalse(permit.blocksAllInteractiveDispatches)

        XCTAssertEqual(checkDispatchResult(permit, commit: false), .success(true), "voiceCorrection must allow non-commit dispatches")
        XCTAssertEqual(checkDispatchResult(permit, commit: true), .failure(.withheldBeforeDispatch))

        // 2. Adding `.physicalYield` alongside `.voiceCorrection` blocks ALL interactive dispatches.
        permit.addBlocker(.physicalYield)
        XCTAssertEqual(permit.activeBlockers, [.voiceCorrection, .physicalYield])
        XCTAssertTrue(permit.blocksAllInteractiveDispatches)

        XCTAssertEqual(checkDispatchResult(permit, commit: false), .failure(.withheldBeforeDispatch))
        XCTAssertEqual(checkDispatchResult(permit, commit: true), .failure(.withheldBeforeDispatch))

        // 3. Clearing `.voiceCorrection` via `releaseHold()` MUST NOT clear `.physicalYield`.
        let waiterCompleted = SharedLockedBox(false)
        let waiterResult = SharedLockedBox<Bool?>(nil)
        let waiterTask = Task { @MainActor in
            let ok = await permit.waitForCommit()
            waiterResult.value = ok
            waiterCompleted.value = true
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(waiterCompleted.value)

        permit.releaseHold()
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(permit.activeBlockers, [.physicalYield])
        XCTAssertTrue(permit.isHeld)
        XCTAssertFalse(waiterCompleted.value, "Removing voiceCorrection must NOT wake waiter while physicalYield remains active")

        // 4. Adding `.pendingApproval` and removing `.physicalYield` leaves `.pendingApproval` intact.
        permit.addBlocker(.pendingApproval)
        XCTAssertEqual(permit.activeBlockers, [.physicalYield, .pendingApproval])
        permit.removeBlocker(.physicalYield)
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(permit.activeBlockers, [.pendingApproval])
        XCTAssertTrue(permit.isHeld)
        XCTAssertFalse(waiterCompleted.value, "Removing physicalYield must NOT wake waiter while pendingApproval remains active")
        XCTAssertEqual(checkDispatchResult(permit, commit: false), .failure(.withheldBeforeDispatch))

        // 5. Removing the final blocker wakes waiter cleanly with `true`.
        permit.removeBlocker(.pendingApproval)
        let woke = await waitUntil(timeoutSeconds: 1.5) { waiterCompleted.value }
        XCTAssertTrue(woke)
        XCTAssertEqual(waiterResult.value, true)
        XCTAssertTrue(permit.activeBlockers.isEmpty)
        XCTAssertFalse(permit.isHeld)
        _ = await waiterTask.value
    }

    @MainActor
    func testWaitForDispatchNonCommitWakesImmediatelyWhenPhysicalYieldClearsUnderVoiceCorrection() async {
        let permit = ExecutionPermit()
        permit.addBlocker(.voiceCorrection)
        permit.addBlocker(.physicalYield)

        let nonCommitWoke = SharedLockedBox(false)
        let nonCommitResult = SharedLockedBox<Bool?>(nil)
        let commitWoke = SharedLockedBox(false)
        let commitResult = SharedLockedBox<Bool?>(nil)

        let nonCommitWaiter = Task { @MainActor in
            let ok = await permit.waitForDispatch(commit: false)
            nonCommitResult.value = ok
            nonCommitWoke.value = true
        }
        let commitWaiter = Task { @MainActor in
            let ok = await permit.waitForCommit()
            commitResult.value = ok
            commitWoke.value = true
        }

        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(nonCommitWoke.value)
        XCTAssertFalse(commitWoke.value)

        // Removing `.physicalYield` while `.voiceCorrection` remains active MUST immediately unblock
        // `waitForDispatch(commit: false)` without prematurely waking `waitForCommit()`.
        permit.removeBlocker(.physicalYield)
        let nonCommitResumed = await waitUntil(timeoutSeconds: 1.5) { nonCommitWoke.value }
        XCTAssertTrue(nonCommitResumed, "Non-commit waiter must wake immediately once physicalYield clears")
        XCTAssertEqual(nonCommitResult.value, true)
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(commitWoke.value, "Commit waiter must stay parked while voiceCorrection remains active")

        // Clearing `.voiceCorrection` now unblocks the commit waiter cleanly.
        permit.releaseHold()
        let commitResumed = await waitUntil(timeoutSeconds: 1.5) { commitWoke.value }
        XCTAssertTrue(commitResumed)
        XCTAssertEqual(commitResult.value, true)

        _ = await nonCommitWaiter.value
        _ = await commitWaiter.value
    }

    @MainActor
    func testShowDesktopAndConcurrentPermitRevokeNeverDeadlockMainThread() async throws {
        // Deterministic negative-control regression for the AB-BA lock inversion where
        // `executeHotkey(.showDesktop)` previously invoked `VirtualInput.triggerShowDesktop()`
        // while holding `permit.lock`.
        let previousSPI = VirtualInput.ShowDesktopHooks.shared.spiOverride
        defer { VirtualInput.ShowDesktopHooks.shared.spiOverride = previousSPI }

        let activePermitBox = SharedLockedBox<ExecutionPermit?>(nil)
        let hookRanOnMain = SharedLockedBox(false)
        let lockProbeSucceeded = SharedLockedBox(false)
        let hookInvocations = SharedLockedBox(0)

        VirtualInput.ShowDesktopHooks.shared.spiOverride = { _ in
            hookInvocations.mutate { $0 += 1 }
            let isMain = Thread.isMainThread
            hookRanOnMain.value = isMain

            // Timed cross-thread lock-acquisition probe while `triggerShowDesktop()` runs on main:
            // if `permit.lock` were held across the main-thread call, this probe would deadlock and time out!
            if let permit = activePermitBox.value {
                let probeDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInteractive).async {
                    permit.addBlocker(.voiceCorrection)
                    permit.removeBlocker(.voiceCorrection)
                    probeDone.signal()
                }
                lockProbeSucceeded.value = (probeDone.wait(timeout: .now() + 1.0) == .success)
            }
            return isMain
        }

        let monitor = PhysicalInputMonitor()
        var delegates = CommandExecutor.Delegates()
        delegates.checkSecureInput = { false }
        let executor = CommandExecutor(
            target: .localMac,
            settings: .init(symbolicHotkeysEnabled: true, postEvents: true),
            physicalMonitor: monitor,
            periodGuard: PeriodSubstitutionGuard(readEnabled: { false }, writeEnabled: { _ in }),
            delegates: delegates
        )

        // 1. Deterministic lock-free proof: `triggerShowDesktop` executes on MainThread while another
        //    thread acquires/releases `permit.lock` cleanly without timing out.
        let deterministicPermit = ExecutionPermit()
        activePermitBox.value = deterministicPermit
        let completed = try await ExecutionPermit.$current.withValue(deterministicPermit) {
            try await executor.execute(SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop"))
        }
        XCTAssertTrue(completed.summary.contains("CoreDockSendNotification"))
        XCTAssertTrue(hookRanOnMain.value, "triggerShowDesktop must run on main thread")
        XCTAssertTrue(lockProbeSucceeded.value, "permit.lock MUST NOT be held while triggerShowDesktop runs on main thread")
        XCTAssertEqual(hookInvocations.value, 1)

        // 2. Concurrent `revoke()` + `show_desktop` stress loop with zero deadlock.
        activePermitBox.value = nil
        for iteration in 0..<20 {
            let permit = ExecutionPermit()
            let cmd = SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop")
            let execTask = Task.detached(priority: .userInitiated) {
                try await ExecutionPermit.$current.withValue(permit) {
                    try await executor.execute(cmd)
                }
            }
            if iteration % 2 == 0 {
                permit.addBlocker(.voiceCorrection)
                permit.removeBlocker(.voiceCorrection)
            } else {
                permit.revoke()
            }
            do {
                let res = try await execTask.value
                XCTAssertTrue(res.summary.contains("CoreDockSendNotification"))
            } catch let err as DesktopControlError {
                if case .userInputConflict = err {
                    // Expected when `revoke()` won the race.
                } else {
                    XCTFail("Unexpected DesktopControlError: \(err)")
                }
            }
        }

        // 3. Explicit post-revoke guarantee: after `revoke()` returns, ZERO post-revoke bodies run.
        for _ in 0..<30 {
            let permit = ExecutionPermit()
            let worker = Task.detached(priority: .userInitiated) {
                await ExecutionPermit.$current.withValue(permit) {
                    for i in 0..<15 {
                        await VirtualInput.performOffMain {
                            try? ExecutionPermit.post(commit: i % 2 == 0) {}
                        }
                    }
                }
            }

            permit.addBlocker(.physicalYield)
            permit.removeBlocker(.physicalYield)
            permit.revoke()
            await worker.value

            XCTAssertTrue(permit.isRevoked)
            XCTAssertTrue(permit.activeBlockers.isEmpty)

            let postRevokeBodyRan = SharedLockedBox(false)
            for commit in [false, true] {
                let result = await ExecutionPermit.$current.withValue(permit) {
                    await VirtualInput.performOffMain { () -> Result<Bool, DesktopControlError> in
                        do {
                            try ExecutionPermit.post(commit: commit) {
                                postRevokeBodyRan.value = true
                            }
                            return .success(true)
                        } catch let err as DesktopControlError {
                            return .failure(err)
                        } catch {
                            return .failure(.executionFailed(error.localizedDescription))
                        }
                    }
                }
                if case .failure(.userInputConflict) = result {
                    // Expected.
                } else {
                    XCTFail("Post-revoke dispatch (commit=\(commit)) must fail with .userInputConflict, got \(result)")
                }
            }
            XCTAssertFalse(postRevokeBodyRan.value, "Zero post-revoke dispatch bodies may ever execute")
        }
    }

    func testMouseMoveAndDragStepsAtomicallyRespectPhysicalYieldAndRevokeWithZeroSlipThrough() async {
        // Negative control: `warpAndMoveCursor` and `postMouseDrag` MUST gate inside
        // `ExecutionPermit.post(commit: false)` so `.physicalYield` and `revoke()` allow zero slip-through.
        let monitor = PhysicalInputMonitor()
        let blockedPermit = ExecutionPermit()
        blockedPermit.addBlocker(.physicalYield)

        let moveBlocked: Result<Bool, DesktopControlError> = ExecutionPermit.$current.withValue(blockedPermit) {
            do {
                try VirtualInput.warpAndMoveCursor(to: CGPoint(x: 400, y: 300), postEvents: false, physicalMonitor: monitor)
                return .success(true)
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        XCTAssertEqual(moveBlocked, .failure(.withheldBeforeDispatch))

        let dragBlocked: Result<Bool, DesktopControlError> = ExecutionPermit.$current.withValue(blockedPermit) {
            do {
                try VirtualInput.postMouseDrag(to: CGPoint(x: 420, y: 320), button: .left, postEvents: false, physicalMonitor: monitor)
                return .success(true)
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        XCTAssertEqual(dragBlocked, .failure(.withheldBeforeDispatch))

        // Mid-move concurrent revoke/yield via CommandExecutor: zero waypoints emitted after blocker/revoke!
        let emittedAfterRevoke = SharedLockedBox(0)
        let permit = ExecutionPermit()
        let revokedBox = SharedLockedBox(false)
        var delegates = CommandExecutor.Delegates()
        delegates.checkSecureInput = { false }
        delegates.onCursorMoved = { _ in
            if revokedBox.value {
                emittedAfterRevoke.mutate { $0 += 1 }
            }
            // Trigger immediate revoke on first emitted waypoint; no subsequent waypoint may execute.
            revokedBox.value = true
            permit.revoke()
        }
        let executor = CommandExecutor(
            target: .localMac,
            settings: .init(cursorSpeedPreset: .deliberate, postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            ),
            physicalMonitor: monitor,
            periodGuard: PeriodSubstitutionGuard(readEnabled: { false }, writeEnabled: { _ in }),
            delegates: delegates
        )

        let moveCmd = SkydiveAppEvent.Command(
            kind: .move,
            point: SkydiveAppEvent.Point(x: 900, y: 500)
        )
        do {
            _ = try await ExecutionPermit.$current.withValue(permit) {
                try await executor.execute(moveCmd)
            }
            XCTFail("Expected move to abort immediately upon mid-move revoke")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {
                // Expected atomic cancellation.
            } else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(emittedAfterRevoke.value, 0, "Zero move steps may slip through after permit.revoke()")
    }

    // MARK: - 3. Fail-Closed `PendingConfirmReview`, Cross-Turn Invalidation & Honest `Confirmed commands:`

    func testHardApprovalPendingReviewIsFailClosedOnExpiryAndDoesNotWedgeRestart() throws {
        let appSession = SkydiveAppSession()
        let pt = CGPoint(x: 640, y: 400)

        let first = try appSession.startConfirmReview(
            durationMs: 500,
            screenPoint: pt,
            mode: .hardApproval,
            nowMonotonic: 100.0
        )
        XCTAssertEqual(first.mode, .hardApproval)
        XCTAssertEqual(first.phase, .awaitingUser)

        // Before deadline: blocks with `.reviewPending`, and starting another live review fails.
        XCTAssertThrowsError(try appSession.ensureNoPendingReview(nowMonotonic: 100.2)) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewPending)
        }
        XCTAssertThrowsError(
            try appSession.startConfirmReview(durationMs: 500, screenPoint: pt, mode: .hardApproval, nowMonotonic: 100.2)
        ) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewPending)
        }

        // After deadline: MUST FAIL CLOSED with `.reviewExpired` — NEVER silently allow execution!
        XCTAssertThrowsError(try appSession.ensureNoPendingReview(nowMonotonic: 100.6)) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewExpired)
        }
        XCTAssertEqual(appSession.currentPendingReview?.phase, .expired)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, first.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .expired)

        // Repeated call after expiry MUST STILL fail closed (no fail-open on second check!).
        XCTAssertThrowsError(try appSession.ensureNoPendingReview(nowMonotonic: 101.0)) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewExpired)
        }

        // Late approval on an expired `.hardApproval` review MUST be rejected.
        XCTAssertFalse(appSession.approvePendingReview(expectedReviewID: first.id, source: "late_click", nowMonotonic: 101.1))
        XCTAssertEqual(appSession.currentPendingReview?.phase, .expired)

        // Cleanup (`invalidatePendingReview`) on an expired review MUST preserve the first terminal `.expired` resolution.
        XCTAssertTrue(appSession.invalidatePendingReview(reason: "turn_completed", nowMonotonic: 101.15))
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, first.id)
        XCTAssertEqual(
            appSession.latestReviewOutcome?.resolution,
            .expired,
            "Subsequent turn cleanup must never overwrite an already-recorded .expired terminal resolution"
        )

        // Restarting after an expired review (without prior cancel) MUST NOT wedge, AND stale callbacks
        // bound to Review A's UUID MUST NEVER approve or cancel Review B!
        let reviewA = try appSession.startConfirmReview(
            durationMs: 200,
            screenPoint: pt,
            mode: .hardApproval,
            nowMonotonic: 102.0
        )
        XCTAssertThrowsError(try appSession.ensureNoPendingReview(nowMonotonic: 102.3)) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewExpired)
        }
        let reviewB = try appSession.startConfirmReview(
            durationMs: 1000,
            screenPoint: pt,
            mode: .hardApproval,
            nowMonotonic: 102.4
        )
        XCTAssertNotEqual(reviewB.id, reviewA.id)
        XCTAssertEqual(reviewB.phase, .awaitingUser)

        // Stale approval/cancel carrying Review A's ID MUST be rejected and leave Review B untouched.
        XCTAssertFalse(
            appSession.approvePendingReview(expectedReviewID: reviewA.id, source: "stale_hud_approve", nowMonotonic: 102.5),
            "Late approval bound to expired Review A must never approve Review B"
        )
        XCTAssertEqual(appSession.currentPendingReview?.id, reviewB.id)
        XCTAssertEqual(
            appSession.cancelPendingReview(expectedReviewID: reviewA.id, source: "stale_hud_cancel", nowMonotonic: 102.5),
            "Pending review ID mismatch; ignored stale cancel."
        )
        XCTAssertEqual(appSession.currentPendingReview?.id, reviewB.id)

        // Explicit approval matching Review B's ID before deadline succeeds and records provenance.
        XCTAssertTrue(appSession.approvePendingReview(expectedReviewID: reviewB.id, source: "hud_approve", nowMonotonic: 102.6))
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, reviewB.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .approved(source: "hud_approve"))
        XCTAssertNoThrow(try appSession.ensureNoPendingReview(nowMonotonic: 102.7))
    }

    func testSoftPacingReviewTransitionsCleanlyThroughElapsedAndSupportsCancellation() throws {
        let appSession = SkydiveAppSession()
        let pt = CGPoint(x: 320, y: 240)

        let review = try appSession.startConfirmReview(
            durationMs: 300,
            screenPoint: pt,
            mode: .softPacing,
            nowMonotonic: 200.0
        )
        XCTAssertThrowsError(try appSession.ensureNoPendingReview(nowMonotonic: 200.1)) { err in
            XCTAssertEqual(err as? DesktopControlError, .reviewPending)
        }

        let evaluated = appSession.evaluatePendingReview(nowMonotonic: 200.4)
        XCTAssertEqual(evaluated?.phase, .elapsed)

        // Elapsed soft-pacing review allows execution cleanly and records elapsed resolution.
        XCTAssertNoThrow(try appSession.ensureNoPendingReview(nowMonotonic: 200.4))
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, review.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .approved(source: "soft_pacing_elapsed"))

        // Explicit cancellation before consumption wins over elapsed auto-continue.
        let cancelled = try appSession.startConfirmReview(
            durationMs: 300,
            screenPoint: pt,
            mode: .softPacing,
            nowMonotonic: 201.0
        )
        XCTAssertEqual(
            appSession.cancelPendingReview(expectedReviewID: cancelled.id, source: "user_escape", nowMonotonic: 201.1),
            "Cancelled pending review."
        )
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, cancelled.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .cancelled(source: "user_escape"))

        // Model-issued `confirm.cancel` uses explicit `cancelActiveReview`.
        let modelCancelTarget = try appSession.startConfirmReview(
            durationMs: 300,
            screenPoint: pt,
            mode: .hardApproval,
            nowMonotonic: 202.0
        )
        XCTAssertEqual(
            appSession.cancelActiveReview(source: "command", nowMonotonic: 202.1),
            "Cancelled pending review."
        )
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, modelCancelTarget.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .cancelled(source: "command"))
    }

    @MainActor
    func testDesktopSessionInvalidatesPendingReviewAcrossTurnsAndNeverMisreportsCountdownAsConfirmedCommand() async {
        let transport = SharedMockRealtimeTransport()
        let state = AppState()
        // Non-1.0 ptScale fixture (2560x1440 screen over 1280x720 picture -> ptScale = 2.0).
        let frame = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )
        let session = DesktopSession(
            state: state,
            config: .init(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: .init(enabledOverride: false),
            environment: .init(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 777) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.commandExecutor.updateSettings(.init(postEvents: false))

        // 1. Continuation turn after `confirm` must NOT list "Started review countdown" in `Confirmed commands:`,
        //    and queued interactive tail after `confirm` must abort fail-closed without executing.
        var executedTools: [ToolExecutionRecord] = []
        session.onToolExecuted = { executedTools.append($0) }

        session.submitTextPrompt("Ask before clicking delete")
        let sentInitial = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sentInitial)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm 3000 500,300\nclick left\npress enter\n"))
        session.dispatchEventForTesting(.responseDone)

        let sentContinuation = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(sentContinuation)

        // Verify queued tail (`press enter`) was cleared and never executed after `click` hit `.reviewPending`.
        XCTAssertEqual(executedTools.map(\.name), ["confirm", "click"])
        XCTAssertEqual(executedTools.first?.ok, true)
        XCTAssertEqual(executedTools.last?.ok, false)

        let continuationPrompt = await transport.userTexts[1].text
        XCTAssertFalse(
            continuationPrompt.contains("Confirmed commands: confirm: Started review countdown"),
            "Confirmed commands header must never misreport a started review countdown as a confirmed command: \(continuationPrompt)"
        )
        XCTAssertFalse(
            continuationPrompt.contains("Started review countdown"),
            "Pending countdown text must not appear in Confirmed commands: \(continuationPrompt)"
        )
        XCTAssertTrue(
            continuationPrompt.contains("Review: confirm pending (soft_pacing)"),
            "Tier 2 header should honestly report the pending soft-pacing confirm review: \(continuationPrompt)"
        )
        XCTAssertTrue(
            continuationPrompt.contains("[Action review] status=pending mode=soft_pacing"),
            "Tier 2 header should emit dynamic [Action review] pending status: \(continuationPrompt)"
        )

        // 2. Normal turn completion (`stop`) MUST invalidate any leftover pending review.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)

        let clearedOnComplete = await waitUntil {
            session.appSession.currentPendingReview == nil && state.phase == .idle
        }
        XCTAssertTrue(clearedOnComplete)
        XCTAssertEqual(
            session.appSession.latestReviewOutcome?.resolution,
            .invalidated(reason: "turn_completed")
        )

        // 3. Silent turn swap (new user prompt preempting an active turn) MUST invalidate leftover pending review.
        session.submitTextPrompt("Start another confirm")
        let sentTurn2 = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(sentTurn2)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm 5000 400,300\n"))

        let reviewArmed = await waitUntil { session.appSession.currentPendingReview != nil }
        XCTAssertTrue(reviewArmed)

        // Preempt active turn silently with a new text prompt -> old review must NOT leak into the new turn.
        session.submitTextPrompt("Actually do something else")
        let sentTurn3 = await waitUntil { await transport.userTexts.count == 4 }
        XCTAssertTrue(sentTurn3)
        XCTAssertNil(session.appSession.currentPendingReview)
        XCTAssertEqual(
            session.appSession.latestReviewOutcome?.resolution,
            .invalidated(reason: "turn_swapped")
        )

        // 4. Turn failure MUST also invalidate any leftover pending review.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("confirm 5000 400,300\n"))
        let reviewArmedForFail = await waitUntil { session.appSession.currentPendingReview != nil }
        XCTAssertTrue(reviewArmedForFail)

        session.dispatchEventForTesting(.error("simulated transport failure"))
        let clearedOnFail = await waitUntil {
            session.appSession.currentPendingReview == nil && state.phase == .idle
        }
        XCTAssertTrue(clearedOnFail)
        XCTAssertEqual(
            session.appSession.latestReviewOutcome?.resolution,
            .invalidated(reason: "turn_failed")
        )
    }

    // MARK: - 4. Own-App Auxiliary Window Whitelist Registry & Local Takeover Filtering

    @MainActor
    func testOwnWindowWhitelistIgnoresRegisteredAuxiliaryWindowsAndComposingWhileExternalWindowTriggersTakeover() {
        _ = NSApplication.shared
        let registry = SkydiveOwnWindowRegistry()
        let monitor = PhysicalInputMonitor(ownWindowRegistry: registry)
        let state = AppState()
        let hideCount = SharedLockedBox(0)
        let showCount = SharedLockedBox(0)
        let guardCoord = SystemCursorVisibilityGuard(
            operations: .init(
                enableBackgroundCursor: { true },
                hideCursor: { hideCount.mutate { $0 += 1 } },
                showCursor: { showCount.mutate { $0 += 1 } }
            )
        )
        var takeoverCount = 0

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            ownWindowRegistry: registry,
            cursorLocationProvider: { CGPoint(x: 150, y: 150) },
            warpHardwareCursor: { _ in },
            onPhysicalTakeover: { takeoverCount += 1 }
        )
        defer { controller.forceCleanupForTermination() }

        state.agentCursorTarget = CGPoint(x: 600, y: 400)
        state.agentCursorVisible = true
        XCTAssertTrue(controller.isPanelVisible)

        let inkCloseWindowNumber = 42001
        let composerWindowNumber = 42002
        let externalWindowNumber = 99999
        registry.register(windowNumber: inkCloseWindowNumber)
        registry.register(windowNumber: composerWindowNumber)

        // Clicking registered Ink hover `×` panel MUST NOT trigger physical takeover.
        XCTAssertFalse(
            controller.handleObservedLocalMouseEvent(
                at: CGPoint(x: 700, y: 300),
                isMouseButtonDown: true,
                isSyntheticEvent: false,
                windowNumber: inkCloseWindowNumber
            )
        )
        // Moving across registered Composer panel MUST NOT accumulate or trigger takeover.
        XCTAssertFalse(
            controller.handleObservedLocalMouseEvent(
                at: CGPoint(x: 760, y: 90),
                isMouseButtonDown: false,
                isSyntheticEvent: false,
                deltaX: 40,
                deltaY: 0,
                windowNumber: composerWindowNumber
            )
        )
        XCTAssertEqual(takeoverCount, 0)
        XCTAssertFalse(monitor.isInterrupted())
        XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, 0)
        XCTAssertTrue(controller.isPanelVisible)

        // While `state.isTextComposing == true`, local mouse clicks/moves are ignored too.
        state.isTextComposing = true
        XCTAssertFalse(
            controller.handleObservedLocalMouseEvent(
                at: CGPoint(x: 500, y: 500),
                isMouseButtonDown: true,
                isSyntheticEvent: false,
                windowNumber: externalWindowNumber
            )
        )
        XCTAssertEqual(takeoverCount, 0)
        XCTAssertFalse(monitor.isInterrupted())
        state.isTextComposing = false

        // Unregistering removes whitelist protection; external unregistered window click MUST trigger takeover!
        registry.unregister(windowNumber: inkCloseWindowNumber)
        XCTAssertFalse(registry.contains(windowNumber: inkCloseWindowNumber))

        XCTAssertTrue(
            controller.handleObservedLocalMouseEvent(
                at: CGPoint(x: 820, y: 520),
                isMouseButtonDown: true,
                isSyntheticEvent: false,
                windowNumber: externalWindowNumber
            )
        )
        XCTAssertEqual(takeoverCount, 1)
        XCTAssertTrue(monitor.isInterrupted())
        XCTAssertFalse(controller.isPanelVisible)
    }

    @MainActor
    func testGlobalMouseMonitorIgnoresZeroWindowNumberOverOwnVisibleRectAndComposingWhileExternalStillTakesOver() {
        _ = NSApplication.shared
        let registry = SkydiveOwnWindowRegistry()
        let monitor = PhysicalInputMonitor(ownWindowRegistry: registry)
        let state = AppState()
        let guardCoord = SystemCursorVisibilityGuard(operations: .init())
        var takeoverCount = 0

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            ownWindowRegistry: registry,
            windowNumberAtPointProvider: { _ in 0 },
            cursorLocationProvider: { CGPoint(x: 100, y: 100) },
            warpHardwareCursor: { _ in },
            onPhysicalTakeover: { takeoverCount += 1 }
        )
        defer { controller.forceCleanupForTermination() }

        state.agentCursorTarget = CGPoint(x: 600, y: 400)
        state.agentCursorVisible = true
        XCTAssertTrue(controller.isPanelVisible)

        // Register a visible InkClose `×` panel rect in CG coordinates (simulating hovering `×`
        // while an external app is frontmost, where macOS delivers global `.mouseMoved` with windowNumber == 0).
        let inkCloseRectCG = CGRect(x: 688, y: 288, width: 24, height: 24)
        registry.register(windowNumber: 43001, screenRectCG: inkCloseRectCG)

        XCTAssertFalse(
            controller.handleObservedGlobalMouseEvent(
                at: CGPoint(x: 700, y: 300),
                isMouseButtonDown: false,
                isSyntheticEvent: false,
                deltaX: 30,
                deltaY: 0,
                windowNumber: 0
            ),
            "Global mouseMoved with windowNumber == 0 over registered own auxiliary rect must NOT trigger takeover"
        )
        XCTAssertEqual(takeoverCount, 0)
        XCTAssertFalse(monitor.isInterrupted())
        XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, 0)

        // Global monitor also respects `state.isTextComposing == true`.
        state.isTextComposing = true
        XCTAssertFalse(
            controller.handleObservedGlobalMouseEvent(
                at: CGPoint(x: 1200, y: 600),
                isMouseButtonDown: false,
                isSyntheticEvent: false,
                deltaX: 50,
                deltaY: 0,
                windowNumber: 0
            ),
            "Global mouseMoved while composing in Composer must NOT trigger takeover"
        )
        XCTAssertEqual(takeoverCount, 0)
        state.isTextComposing = false

        // Negative control: global mouseMoved with windowNumber == 0 OUTSIDE any registered own rect triggers takeover!
        XCTAssertTrue(
            controller.handleObservedGlobalMouseEvent(
                at: CGPoint(x: 1200, y: 600),
                isMouseButtonDown: false,
                isSyntheticEvent: false,
                deltaX: 40,
                deltaY: 0,
                windowNumber: 0
            ),
            "Global mouseMoved outside registered own rects must still trigger physical takeover"
        )
        XCTAssertEqual(takeoverCount, 1)
        XCTAssertTrue(monitor.isInterrupted())
    }

    @MainActor
    func testClosedAuxiliaryWindowsUnregisterPromptlyOnWindowWillClose() {
        _ = NSApplication.shared
        let state = AppState()

        let notes = NotesWindowController(state: state)
        notes.show()
        let notesWin = notes.ensureWindow()
        let notesWinNum = notesWin.windowNumber
        XCTAssertGreaterThan(notesWinNum, 0)
        XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: notesWinNum))

        // Closing the window (fires NSWindow.willCloseNotification) must unregister immediately before deinit!
        notes.close()
        XCTAssertFalse(
            SkydiveOwnWindowRegistry.shared.contains(windowNumber: notesWinNum),
            "NotesWindowController must unregister on close/windowWillClose while controller is still alive"
        )

        let perms = PermissionsWindowController(state: state)
        perms.show()
        let permsWin = perms.ensureWindow()
        let permsWinNum = permsWin.windowNumber
        XCTAssertGreaterThan(permsWinNum, 0)
        XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: permsWinNum))

        perms.close()
        XCTAssertFalse(
            SkydiveOwnWindowRegistry.shared.contains(windowNumber: permsWinNum),
            "PermissionsWindowController must unregister on close/windowWillClose while controller is still alive"
        )
    }

    @MainActor
    func testRealAuxiliaryPanelsRegisterInteractiveWindowNumbersAndCleanUpOnDeinit() {
        _ = NSApplication.shared
        let state = AppState()

        var composerWinNum = 0
        var controlsWinNum = 0
        var inkCloseWinNum = 0
        var inkOverlayWinNum = 0
        var narrationCloseWinNum = 0
        var narrationMainWinNum = 0
        var canvasWinNum = 0

        autoreleasepool {
            let composer = ComposerPanelController(state: state)
            composer.show()
            composerWinNum = composer.composerPanelForTesting.windowNumber
            controlsWinNum = composer.statusControlsPanelForTesting.windowNumber

            let canvas = DesktopCanvasPanelController(state: state)
            canvas.show()
            inkCloseWinNum = canvas.inkClosePanelForTesting.windowNumber
            inkOverlayWinNum = canvas.inkOverlayPanelForTesting.windowNumber

            let narration = NarrationCapsulePanelController(state: state)
            narration.show()
            narrationCloseWinNum = narration.closeButtonPanelForTesting.windowNumber
            narrationMainWinNum = narration.mainPanelForTesting.windowNumber

            // Open a floating canvas window and verify it joins the whitelist dynamically.
            state.openFloatingCanvas(
                id: "board_test",
                title: "Board",
                screenRect: CGRect(x: 100, y: 100, width: 320, height: 240)
            )
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            canvasWinNum = canvas.floatingCanvasPanelForTesting(id: "board_test")?.windowNumber ?? 0

            XCTAssertGreaterThan(composerWinNum, 0)
            XCTAssertGreaterThan(controlsWinNum, 0)
            XCTAssertGreaterThan(inkCloseWinNum, 0)
            XCTAssertGreaterThan(narrationCloseWinNum, 0)
            XCTAssertGreaterThan(canvasWinNum, 0)

            XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: composerWinNum))
            XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: controlsWinNum))
            XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: inkCloseWinNum))
            XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: narrationCloseWinNum))
            XCTAssertTrue(SkydiveOwnWindowRegistry.shared.contains(windowNumber: canvasWinNum))

            // Click-through full-screen/main overlays MUST NOT be registered in the own-window whitelist.
            XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: inkOverlayWinNum))
            XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: narrationMainWinNum))

            narration.hide()
            canvas.hide()
            composer.hide()
        }

        // After controllers deallocate, their window numbers must be unregistered cleanly.
        XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: composerWinNum))
        XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: controlsWinNum))
        XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: inkCloseWinNum))
        XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: narrationCloseWinNum))
        XCTAssertFalse(SkydiveOwnWindowRegistry.shared.contains(windowNumber: canvasWinNum))
    }
}
