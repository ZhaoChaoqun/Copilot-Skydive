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
    func testShowDesktopAndConcurrentPermitRevokeNeverDeadlockMainThread() async throws {
        // Negative-control regression for the AB-BA lock inversion where `executeHotkey(.showDesktop)`
        // previously called `VirtualInput.triggerShowDesktop()` (`runOnMainSync`) while holding `permit.lock`.
        let previousSPI = VirtualInput.ShowDesktopHooks.shared.spiOverride
        defer { VirtualInput.ShowDesktopHooks.shared.spiOverride = previousSPI }

        let hookInvocations = SharedLockedBox(0)
        VirtualInput.ShowDesktopHooks.shared.spiOverride = { _ in
            // Force a real main-thread check inside the hook to mirror live `CoreDockSendNotification`.
            let onMain: Bool = VirtualInput.runOnMainSync {
                hookInvocations.mutate { $0 += 1 }
                return Thread.isMainThread
            }
            return onMain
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

        // 1. Live show_desktop succeeds on open permit while main thread is concurrently mutating blockers.
        for iteration in 0..<25 {
            let permit = ExecutionPermit()
            let cmd = SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop")
            let execTask = Task.detached(priority: .userInitiated) {
                try await ExecutionPermit.$current.withValue(permit) {
                    try await executor.execute(cmd)
                }
            }

            // Concurrently hammer `addBlocker` / `removeBlocker` / `revoke` from MainActor.
            if iteration % 2 == 0 {
                permit.addBlocker(.voiceCorrection)
                permit.removeBlocker(.voiceCorrection)
            } else {
                permit.revoke()
            }

            do {
                let completed = try await execTask.value
                XCTAssertTrue(completed.summary.contains("CoreDockSendNotification"))
            } catch let err as DesktopControlError {
                if case .userInputConflict = err {
                    // Expected when `revoke()` won the race.
                } else {
                    XCTFail("Unexpected DesktopControlError: \(err)")
                }
            }
        }
        XCTAssertGreaterThan(hookInvocations.value, 0)

        // 2. High-contention concurrent `revoke()` + `post(commit:)` stress test across inputQueue & MainActor.
        for _ in 0..<40 {
            let permit = ExecutionPermit()
            let postRevokeBodyRan = SharedLockedBox(false)
            let revokedFlag = SharedLockedBox(false)

            let worker = Task.detached(priority: .userInitiated) {
                await ExecutionPermit.$current.withValue(permit) {
                    for i in 0..<20 {
                        await VirtualInput.performOffMain {
                            let commit = (i % 2 == 0)
                            do {
                                try ExecutionPermit.post(commit: commit) {
                                    if revokedFlag.value {
                                        postRevokeBodyRan.value = true
                                    }
                                }
                            } catch {
                                // Expected once revoked or blocked.
                            }
                        }
                    }
                }
            }

            permit.addBlocker(.physicalYield)
            permit.removeBlocker(.physicalYield)
            revokedFlag.value = true
            permit.revoke()

            await worker.value
            XCTAssertTrue(permit.isRevoked)
            XCTAssertTrue(permit.activeBlockers.isEmpty)
        }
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
        XCTAssertFalse(appSession.approvePendingReview(source: "late_click", nowMonotonic: 101.1))
        XCTAssertEqual(appSession.currentPendingReview?.phase, .expired)

        // Starting a fresh confirm review over an expired review MUST NOT wedge.
        let second = try appSession.startConfirmReview(
            durationMs: 1000,
            screenPoint: pt,
            mode: .hardApproval,
            nowMonotonic: 101.2
        )
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(second.phase, .awaitingUser)

        // Explicit approval before deadline succeeds and records provenance.
        XCTAssertTrue(appSession.approvePendingReview(source: "hud_approve", nowMonotonic: 101.5))
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, second.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .approved(source: "hud_approve"))
        XCTAssertNoThrow(try appSession.ensureNoPendingReview(nowMonotonic: 101.6))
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
        XCTAssertEqual(appSession.cancelPendingReview(source: "user_escape", nowMonotonic: 201.1), "Cancelled pending review.")
        XCTAssertNil(appSession.currentPendingReview)
        XCTAssertEqual(appSession.latestReviewOutcome?.reviewID, cancelled.id)
        XCTAssertEqual(appSession.latestReviewOutcome?.resolution, .cancelled(source: "user_escape"))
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
            continuationPrompt.contains("Review: confirm pending (hard_approval)"),
            "Tier 2 header should honestly report the pending hard-approval review: \(continuationPrompt)"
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
