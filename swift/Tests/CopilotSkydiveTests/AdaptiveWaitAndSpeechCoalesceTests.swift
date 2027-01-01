import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

/// Focused deterministic unit tests for:
/// 1. Same-window localized `AdaptiveWaitController` (`EarlyExitWaitDetector` + `performAdaptiveSleep`)
///    early-exit acceleration with strict `hard` sleep preservation and zero-change/spinner safety.
/// 2. Continuation-boundary active follow-up voice speech hold & coalescing (eliminating wasted
///    `stop`-only continuation rounds while preserving fast brake, gameplay throughput, and bounded timeout).
final class AdaptiveWaitAndSpeechCoalesceTests: XCTestCase {

    // MARK: - Helpers

    /// Builds a 32×20 (`640`-byte) grayscale luma thumbnail with a uniform background and optional
    /// modified `4×4` tile blocks (`bx` in `0..<8`, `by` in `0..<5`).
    private func makeLumaThumbnail(
        base: UInt8 = 40,
        changedTiles: [(bx: Int, by: Int, value: UInt8)] = []
    ) -> [UInt8] {
        let width = ScreenCaptureManager.lumaThumbnailWidth
        let height = ScreenCaptureManager.lumaThumbnailHeight
        let block = ScreenCaptureManager.lumaThumbnailBlockSize
        var thumb = [UInt8](repeating: base, count: width * height)
        for tile in changedTiles {
            let xStart = tile.bx * block
            let yStart = tile.by * block
            for y in yStart..<min(yStart + block, height) {
                for x in xStart..<min(xStart + block, width) {
                    thumb[y * width + x] = tile.value
                }
            }
        }
        return thumb
    }

    private func nearFieldMetrics(peak: Double = 0.06) -> SpeechUtteranceMetrics {
        SpeechUtteranceMetrics(peakRMS: peak, meanRMS: peak * 0.5, speechDurationMs: 320, frameCount: 10)
    }

    // MARK: - 1. AdaptiveWaitController: Localized Same-Window Early-Exit

    func testEarlyExitWaitDetectorLocalizedSameWindowDeltaStabilizesAfterFloorWhileRejectingZeroChangeAndActiveSpinner() {
        let baseThumb = makeLumaThumbnail(base: 40)
        // 2 out of 40 tiles (5% of screen) jump by +60 luma:
        // global MAD = 0.05 * 60 = 3.0 (< 8.0 macro threshold),
        // localized 4x4 max-block MAD = 60.0 (>= 6.0 local threshold).
        let chatMessageThumb = makeLumaThumbnail(base: 40, changedTiles: [(5, 3, 100), (6, 3, 100)])
        XCTAssertLessThan(
            ScreenCaptureManager.thumbnailMAD(chatMessageThumb, baseThumb),
            DesktopSession.EarlyExitWaitDetector.macroJumpThreshold
        )
        XCTAssertGreaterThanOrEqual(
            ScreenCaptureManager.thumbnailMaxBlockMAD(chatMessageThumb, baseThumb),
            DesktopSession.EarlyExitWaitDetector.localJumpThreshold
        )

        // Case A: Localized same-window transition respects `localMinFloorMs` (240ms) and exits after >= 2 quiet frames.
        var localStatic = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        XCTAssertFalse(localStatic.observe(elapsedMs: 88, currentPID: 100, currentThumb: chatMessageThumb))
        XCTAssertFalse(localStatic.observe(elapsedMs: 176, currentPID: 100, currentThumb: chatMessageThumb))
        // Even with 2 quiet frames at 220ms, must NOT exit before `localMinFloorMs` (240ms).
        XCTAssertFalse(localStatic.observe(elapsedMs: 220, currentPID: 100, currentThumb: chatMessageThumb))
        XCTAssertTrue(localStatic.observe(elapsedMs: 264, currentPID: 100, currentThumb: chatMessageThumb))
        XCTAssertEqual(localStatic.lastExitTrigger, "local_jump")

        // Case B: Zero-change frames (before page load/animation starts) NEVER trigger early exit.
        var zeroChange = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        for step in 1...10 {
            XCTAssertFalse(
                zeroChange.observe(elapsedMs: Double(step) * 88.0, currentPID: 100, currentThumb: baseThumb),
                "Zero-change screen must never prematurely early-exit"
            )
        }

        // Case C: Active localized spinner/animation (2 tiles keep alternating every frame, global MAD only 3.0)
        // must NEVER trigger early exit until motion genuinely settles.
        let spinnerFrameA = makeLumaThumbnail(base: 40, changedTiles: [(3, 2, 100), (4, 2, 40)])
        let spinnerFrameB = makeLumaThumbnail(base: 40, changedTiles: [(3, 2, 40), (4, 2, 100)])
        var spinner = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        for step in 1...10 {
            let thumb = (step % 2 == 1) ? spinnerFrameA : spinnerFrameB
            XCTAssertFalse(
                spinner.observe(elapsedMs: Double(step) * 88.0, currentPID: 100, currentThumb: thumb),
                "Still-animating localized spinner must not exit early"
            )
        }

        // Case D: SCStream sequence-aware duplicate-frame guard:
        // Duplicate polls within < 84ms of the last visual sample do NOT count as quiet frames,
        // while full damage-free `.idle` intervals (>= 84ms) cleanly advance quiet count.
        var sequenced = DesktopSession.EarlyExitWaitDetector(
            baselinePID: 100,
            baselineThumb: baseThumb,
            initialSequence: 10
        )
        XCTAssertFalse(sequenced.observe(elapsedMs: 88, currentPID: 100, currentThumb: chatMessageThumb, sequence: 11))
        // Duplicate read 42ms later (< 84ms): must NOT increment quiet count.
        XCTAssertFalse(sequenced.observe(elapsedMs: 130, currentPID: 100, currentThumb: chatMessageThumb, sequence: 11))
        // Full 88ms no-damage interval -> quiet #1.
        XCTAssertFalse(sequenced.observe(elapsedMs: 176, currentPID: 100, currentThumb: chatMessageThumb, sequence: 11))
        // Duplicate read 34ms later (< 84ms): must NOT increment quiet count.
        XCTAssertFalse(sequenced.observe(elapsedMs: 210, currentPID: 100, currentThumb: chatMessageThumb, sequence: 11))
        // Second full no-damage interval (264ms >= 240ms) -> quiet #2 -> early exit!
        XCTAssertTrue(sequenced.observe(elapsedMs: 264, currentPID: 100, currentThumb: chatMessageThumb, sequence: 11))
        XCTAssertEqual(sequenced.lastExitTrigger, "local_jump")

        // Case E: Pre-action baseline (`seedStartState`) detects repaint that finished during the
        // preceding click/press before `sleep` began, while still enforcing `localMinFloorMs` + >=2 quiet frames.
        var preSeeded = DesktopSession.EarlyExitWaitDetector(
            baselinePID: 100,
            baselineThumb: baseThumb,
            initialSequence: 20
        )
        preSeeded.seedStartState(currentPID: 100, currentThumb: chatMessageThumb, sequence: 21)
        XCTAssertFalse(preSeeded.observe(elapsedMs: 88, currentPID: 100, currentThumb: chatMessageThumb, sequence: 21))
        XCTAssertFalse(preSeeded.observe(elapsedMs: 176, currentPID: 100, currentThumb: chatMessageThumb, sequence: 21))
        XCTAssertTrue(preSeeded.observe(elapsedMs: 264, currentPID: 100, currentThumb: chatMessageThumb, sequence: 21))
        XCTAssertEqual(preSeeded.lastExitTrigger, "local_jump")

        // Case F (Negative control): Slow +2/frame local fade-in crosses `localJumpThreshold` (+6) at 264ms
        // without pre-accumulating quiet frames before the latch, so it MUST NOT exit at 264ms and must wait
        // for >= 2 quiet frames strictly AFTER crossing the threshold.
        var slowFade = DesktopSession.EarlyExitWaitDetector(baselinePID: 100, baselineThumb: baseThumb)
        let fade42 = makeLumaThumbnail(base: 40, changedTiles: [(5, 3, 42), (6, 3, 42)])
        let fade44 = makeLumaThumbnail(base: 40, changedTiles: [(5, 3, 44), (6, 3, 44)])
        let fade46 = makeLumaThumbnail(base: 40, changedTiles: [(5, 3, 46), (6, 3, 46)])
        XCTAssertFalse(slowFade.observe(elapsedMs: 88, currentPID: 100, currentThumb: fade42))
        XCTAssertFalse(slowFade.observe(elapsedMs: 176, currentPID: 100, currentThumb: fade44))
        XCTAssertFalse(
            slowFade.observe(elapsedMs: 264, currentPID: 100, currentThumb: fade46),
            "Slow +2/frame fade-in must not exit on the poll that first crosses localJumpThreshold"
        )
        // First quiet frame strictly after threshold latch -> still waiting.
        XCTAssertFalse(slowFade.observe(elapsedMs: 352, currentPID: 100, currentThumb: fade46))
        // Second quiet frame strictly after threshold latch -> now settled and exits cleanly.
        XCTAssertTrue(slowFade.observe(elapsedMs: 440, currentPID: 100, currentThumb: fade46))
        XCTAssertEqual(slowFade.lastExitTrigger, "local_jump")
    }

    func testPerformAdaptiveSleepLocalizedSameWindowEarlyExitsWellUnder500msWhileHardAndSpinnerSleepFull() async {
        let baseThumb = makeLumaThumbnail(base: 40)
        let tabSwitchThumb = makeLumaThumbnail(
            base: 40,
            changedTiles: [(1, 1, 95), (2, 1, 95), (1, 2, 95), (2, 2, 95)]
        )
        let spinnerA = makeLumaThumbnail(base: 40, changedTiles: [(4, 2, 110), (5, 2, 40)])
        let spinnerB = makeLumaThumbnail(base: 40, changedTiles: [(4, 2, 40), (5, 2, 110)])

        let coordinator = TurnEpochCoordinator()
        let epoch = coordinator.currentEpoch

        // 1. Same-window localized delta -> stabilizes -> early-exits well under 500ms (~265ms).
        let softPolls = SharedLockedBox<Int>(0)
        let localOutcome = await DesktopSession.performAdaptiveSleep(
            nanoseconds: 800_000_000,
            hard: false,
            expectedEpoch: epoch,
            coordinator: coordinator,
            frontmostPIDProvider: { 500 },
            streamThumbnailProvider: {
                var idx = 0
                softPolls.mutate { $0 += 1; idx = $0 }
                return idx == 1 ? baseThumb : tabSwitchThumb
            }
        )
        XCTAssertTrue(localOutcome.earlyExited)
        XCTAssertEqual(localOutcome.exitReason, .earlyExit)
        XCTAssertEqual(localOutcome.exitTrigger, "local_jump")
        XCTAssertEqual(localOutcome.telemetryFields["exit_trigger"] as? String, "local_jump")
        XCTAssertGreaterThanOrEqual(localOutcome.actualMs, 220.0)
        XCTAssertLessThan(localOutcome.actualMs, 500.0, "Localized same-window soft sleep must exit well under 500ms")

        // 2. `sleep 800 hard` MUST bypass EarlyExitWaitDetector completely and sleep full 800ms.
        let hardProbes = SharedLockedBox<Int>(0)
        let hardOutcome = await DesktopSession.performAdaptiveSleep(
            nanoseconds: 800_000_000,
            hard: true,
            expectedEpoch: epoch,
            coordinator: coordinator,
            frontmostPIDProvider: {
                hardProbes.mutate { $0 += 1 }
                return 500
            },
            streamThumbnailProvider: {
                hardProbes.mutate { $0 += 1 }
                return tabSwitchThumb
            }
        )
        XCTAssertFalse(hardOutcome.earlyExited)
        XCTAssertTrue(hardOutcome.effectiveHard)
        XCTAssertEqual(hardOutcome.exitReason, .completed)
        XCTAssertEqual(hardProbes.value, 0, "Hard sleep must never poll PID or thumbnails")
        XCTAssertGreaterThanOrEqual(hardOutcome.actualMs, 740.0, "Hard sleep must wait the full requested duration")

        // 3. Zero-change frames must NOT exit early (sleeps full 600ms).
        let zeroOutcome = await DesktopSession.performAdaptiveSleep(
            nanoseconds: 600_000_000,
            hard: false,
            expectedEpoch: epoch,
            coordinator: coordinator,
            frontmostPIDProvider: { 500 },
            streamThumbnailProvider: { baseThumb }
        )
        XCTAssertFalse(zeroOutcome.earlyExited)
        XCTAssertEqual(zeroOutcome.exitReason, .completed)
        XCTAssertGreaterThanOrEqual(zeroOutcome.actualMs, 540.0)

        // 4. Continuous localized spinner animation must NOT exit early (sleeps full 600ms).
        let spinCounter = SharedLockedBox<Int>(0)
        let spinnerOutcome = await DesktopSession.performAdaptiveSleep(
            nanoseconds: 600_000_000,
            hard: false,
            expectedEpoch: epoch,
            coordinator: coordinator,
            frontmostPIDProvider: { 500 },
            streamThumbnailProvider: {
                var idx = 0
                spinCounter.mutate { $0 += 1; idx = $0 }
                if idx == 1 { return baseThumb }
                return (idx % 2 == 0) ? spinnerA : spinnerB
            }
        )
        XCTAssertFalse(spinnerOutcome.earlyExited)
        XCTAssertEqual(spinnerOutcome.exitReason, .completed)
        XCTAssertGreaterThanOrEqual(spinnerOutcome.actualMs, 540.0)

        // 5. Pre-action baseline sample already diverged before sleep started -> settles and early-exits < 500ms.
        let preSample = ScreenCaptureManager.StreamThumbnailSample(
            sequence: 100,
            displayID: CGMainDisplayID(),
            timestamp: CFAbsoluteTimeGetCurrent(),
            thumbnail: baseThumb
        )
        let postSample = ScreenCaptureManager.StreamThumbnailSample(
            sequence: 101,
            displayID: CGMainDisplayID(),
            timestamp: CFAbsoluteTimeGetCurrent(),
            thumbnail: tabSwitchThumb
        )
        let preActionOutcome = await DesktopSession.performAdaptiveSleep(
            nanoseconds: 800_000_000,
            hard: false,
            expectedEpoch: epoch,
            coordinator: coordinator,
            frontmostPIDProvider: { 500 },
            streamSampleProvider: { postSample },
            preActionBaselinePID: 500,
            preActionBaselineSample: preSample
        )
        XCTAssertTrue(preActionOutcome.earlyExited)
        XCTAssertEqual(preActionOutcome.exitTrigger, "local_jump")
        XCTAssertGreaterThanOrEqual(preActionOutcome.actualMs, 220.0)
        XCTAssertLessThan(preActionOutcome.actualMs, 500.0)
    }

    // MARK: - 2. Continuation-Boundary Active Follow-Up Speech Coalescing

    func testContinuationSpeechHoldEligibilityGateIsAppAgnosticAndSkipsRapidKeyboardAndErrors() throws {
        let moveCmd = try DesktopCommandSyntax.parseCommandLine("move 120,700")
        let clickCmd = try DesktopCommandSyntax.parseCommandLine("click")
        let sleepCmd = try DesktopCommandSyntax.parseCommandLine("sleep 800")
        let spotlightCmd = try DesktopCommandSyntax.parseCommandLine("hotkey spotlight")
        let upCmd = try DesktopCommandSyntax.parseCommandLine("press up")
        let leftCmd = try DesktopCommandSyntax.parseCommandLine("press left")

        // Foreground app switch is eligible on any round.
        XCTAssertTrue(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 3,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            foregroundAppSwitched: true,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))

        // Spotlight launch is eligible on any round.
        XCTAssertTrue(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 2,
            executedCommands: [spotlightCmd, sleepCmd],
            foregroundAppSwitched: false,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))

        // Round 1 short single-intent prep step is eligible.
        XCTAssertTrue(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 1,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            foregroundAppSwitched: false,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))

        // Continuous rapid unmodified keyboard bursts (e.g. gameplay) are NEVER held.
        XCTAssertFalse(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 1,
            executedCommands: [upCmd, leftCmd, upCmd],
            foregroundAppSwitched: false,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))

        // Active held mouse/key state (e.g. mid-drag `hold left`) is NEVER held across rounds.
        XCTAssertFalse(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 1,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            hasHeldInputs: true,
            foregroundAppSwitched: true,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))

        // Error recovery batches are NEVER held.
        XCTAssertFalse(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 1,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            foregroundAppSwitched: true,
            abortedBatchOnError: true,
            hasErrorDiagnostics: false
        ))
        XCTAssertFalse(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 1,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            foregroundAppSwitched: true,
            abortedBatchOnError: false,
            hasErrorDiagnostics: true
        ))

        // Later same-app non-Spotlight rounds are not held.
        XCTAssertFalse(DesktopSession.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: 3,
            executedCommands: [moveCmd, clickCmd, sleepCmd],
            foregroundAppSwitched: false,
            abortedBatchOnError: false,
            hasErrorDiagnostics: false
        ))
    }

    @MainActor
    func testActiveFollowUpSpeechAtContinuationBoundaryHoldsAndCoalescesIntoSingleRoundWithoutWastedStopCall() async throws {
        _ = NSApplication.shared
        let transport = SharedMockRealtimeTransport()
        let activeApp = SharedLockedBox<AppIdentity>(
            AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100)
        )
        let captureCount = SharedLockedBox<Int>(0)
        let frame = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )
        let state = AppState()
        state.isVoiceActive = true

        final class CoalesceFollowUpRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.96], latencyMs: 8.0)
            }
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    captureCount.mutate { $0 += 1 }
                    return frame
                },
                frontmostAppProvider: { activeApp.value },
                clickAction: { _, _, _, _ in
                    // Simulate Dock click switching frontmost application to target app.
                    activeApp.value = AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 200)
                },
                moveAction: { _ in },
                postActionSleep: { _ in }
            ),
            voiceRouter: CoalesceFollowUpRouter()
        )
        defer { session.interrupt(playCue: false) }
        session.frontmostWindowIDProviderForTesting = { pid in CGWindowID(pid * 10) }
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
        session.continuationSpeechHoldTimeoutMsForTesting = 1_500

        // Turn starts with "Open Teams."
        session.dispatchEventForTesting(
            .userTranscript("Open Teams.", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_open"
        )
        let turn1Sent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(turn1Sent)
        session.dispatchEventForTesting(.responseCreated)

        // User starts speaking follow-up clause mid-turn while Round 1 clicks Dock and settles.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_followup")
        session.dispatchEventForTesting(.assistantTextDelta("move 120,680\nclick\nsleep 800\n"))
        session.dispatchEventForTesting(.responseDone)

        // Continuation boundary MUST hold instead of firing a wasted `stop`-only Round 2!
        let holding = await waitUntil { session.isHoldingContinuationForActiveSpeechForTesting }
        XCTAssertTrue(holding, "Continuation must pause briefly while follow-up utterance is actively spoken")
        try? await Task.sleep(nanoseconds: 60_000_000)
        let countWhileHolding = await transport.userTexts.count
        XCTAssertEqual(countWhileHolding, 1, "No wasted stop-only continuation call may fire during active speech hold")
        let capturesWhileHolding = captureCount.value
        XCTAssertEqual(capturesWhileHolding, 1, "No extra screenshot capture should run before speech resolves")

        // User finishes speaking follow-up instruction during the hold window.
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_followup")
        session.dispatchEventForTesting(
            .userTranscript("send a message to myself, leave early.", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_followup"
        )

        // Exactly ONE coalesced Round 2 fires with ONE fresh screenshot and the new user request!
        let coalescedSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(coalescedSent, "Arriving Final must coalesce immediately into Round 2")
        try? await Task.sleep(nanoseconds: 60_000_000)

        let requests = await transport.userTexts
        XCTAssertEqual(requests.count, 2, "Must send exactly 1 initial + 1 coalesced continuation request (0 wasted rounds)")
        XCTAssertTrue(requests[1].hasJPEG, "Coalesced Round 2 must include a fresh screenshot")
        XCTAssertTrue(requests[1].text.contains("send a message to myself, leave early."), requests[1].text)
        XCTAssertTrue(requests[1].text.contains("[EffectLedger]"), requests[1].text)
        XCTAssertEqual(captureCount.value, 2, "Exactly 1 initial capture + 1 fresh post-switch capture")
        let cancels = await transport.cancelResponseCount
        XCTAssertEqual(cancels, 0, "No in-flight cloud response had to be cancelled")
        XCTAssertFalse(session.isHoldingContinuationForActiveSpeechForTesting)
    }

    @MainActor
    func testContinuationSpeechHoldResumesCleanlyOnDiscardedSpeechIgnoredFillerAndBoundedTimeout() async throws {
        _ = NSApplication.shared
        let frame = makeSharedSyntheticFrame()

        // --- Subcase A: Discarded noise wakes hold immediately and resumes normal continuation ---
        do {
            let transport = SharedMockRealtimeTransport()
            let activeApp = SharedLockedBox<AppIdentity>(
                AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100)
            )
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { activeApp.value },
                    clickAction: { _, _, _, _ in
                        activeApp.value = AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 200)
                    },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { pid in CGWindowID(pid * 10) }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            session.continuationSpeechHoldTimeoutMsForTesting = 1_800

            session.dispatchEventForTesting(.userTranscript("Open Teams.", isFinal: true), telemetryUtteranceID: "u_a1")
            let a1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(a1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_noise")
            session.dispatchEventForTesting(.assistantTextDelta("click\nsleep 800\n"))
            session.dispatchEventForTesting(.responseDone)
            let aHolding = await waitUntil { session.isHoldingContinuationForActiveSpeechForTesting }
            XCTAssertTrue(aHolding)

            let discardStart = CFAbsoluteTimeGetCurrent()
            session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "u_noise")
            let aResumed = await waitUntil { await transport.userTexts.count == 2 }
            XCTAssertTrue(aResumed)
            let resumeMs = (CFAbsoluteTimeGetCurrent() - discardStart) * 1000.0
            XCTAssertLessThan(resumeMs, 350.0, "Discarded speech must wake hold immediately instead of waiting for timeout")
        }

        // --- Subcase B: Ignored filler Final ("嗯") wakes hold immediately and resumes normal continuation ---
        do {
            let transport = SharedMockRealtimeTransport()
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 200) },
                    clickAction: { _, _, _, _ in },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 2000 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            session.continuationSpeechHoldTimeoutMsForTesting = 1_800

            session.dispatchEventForTesting(.userTranscript("Click chat", isFinal: true), telemetryUtteranceID: "u_b1")
            let b1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(b1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_filler")
            session.dispatchEventForTesting(.assistantTextDelta("click\nsleep 800\n"))
            session.dispatchEventForTesting(.responseDone)
            let bHolding = await waitUntil { session.isHoldingContinuationForActiveSpeechForTesting }
            XCTAssertTrue(bHolding)

            let fillerStart = CFAbsoluteTimeGetCurrent()
            session.dispatchEventForTesting(
                .userTranscript("嗯", isFinal: true, utteranceMetrics: nearFieldMetrics()),
                telemetryUtteranceID: "u_filler"
            )
            let bResumed = await waitUntil { await transport.userTexts.count == 2 }
            XCTAssertTrue(bResumed)
            let resumeMs = (CFAbsoluteTimeGetCurrent() - fillerStart) * 1000.0
            XCTAssertLessThan(resumeMs, 350.0, "Ignored filler Final must wake hold immediately")
        }

        // --- Subcase C: Bounded timeout resumes cleanly even with frozen monotonic clock (zero hang/deadlock) ---
        do {
            let transport = SharedMockRealtimeTransport()
            let activeApp = SharedLockedBox<AppIdentity>(
                AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100)
            )
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { activeApp.value },
                    clickAction: { _, _, _, _ in
                        activeApp.value = AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 200)
                    },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { pid in CGWindowID(pid * 10) }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            // Frozen clock verifies timeoutTask wake exits cleanly without looping.
            session.monotonicNowProvider = { 500.0 }
            session.continuationSpeechHoldTimeoutMsForTesting = 150

            session.dispatchEventForTesting(.userTranscript("Open Teams.", isFinal: true), telemetryUtteranceID: "u_c1")
            let c1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(c1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stuck")
            session.dispatchEventForTesting(.assistantTextDelta("click\nsleep 800\n"))
            session.dispatchEventForTesting(.responseDone)

            let holdStart = CFAbsoluteTimeGetCurrent()
            let cResumed = await waitUntil { await transport.userTexts.count == 2 }
            XCTAssertTrue(cResumed)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - holdStart) * 1000.0
            XCTAssertGreaterThanOrEqual(elapsedMs, 110.0, "Hold should wait up to bounded timeout before proceeding")
            XCTAssertLessThan(elapsedMs, 800.0, "Hold must expire cleanly at bounded timeout without hanging")
            XCTAssertFalse(session.isHoldingContinuationForActiveSpeechForTesting)
        }
    }

    @MainActor
    func testContinuationSpeechHoldPreservesFastBrakeAndNeverBlocksRapidKeyboardGameplay() async throws {
        _ = NSApplication.shared
        let frame = makeSharedSyntheticFrame()

        // --- Subcase A: Barge-in brake ("stop") during continuation hold aborts turn immediately ---
        do {
            let transport = SharedMockRealtimeTransport()
            let activeApp = SharedLockedBox<AppIdentity>(
                AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100)
            )
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { activeApp.value },
                    clickAction: { _, _, _, _ in
                        activeApp.value = AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 200)
                    },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { pid in CGWindowID(pid * 10) }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            session.continuationSpeechHoldTimeoutMsForTesting = 1_800

            session.dispatchEventForTesting(.userTranscript("Open Teams.", isFinal: true), telemetryUtteranceID: "u_br1")
            let br1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(br1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_br2")
            session.dispatchEventForTesting(.assistantTextDelta("click\nsleep 800\n"))
            session.dispatchEventForTesting(.responseDone)
            let brHolding = await waitUntil { session.isHoldingContinuationForActiveSpeechForTesting }
            XCTAssertTrue(brHolding)

            // Physical Double-Escape cancels the continuation hold immediately (<50ms) without sending Round 2!
            let t0 = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(session.handleDoubleEscape(), .interruptedActiveTurn)
            let interruptMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            XCTAssertLessThan(interruptMs, 50.0)
            try? await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertFalse(session.isHoldingContinuationForActiveSpeechForTesting)
            let count = await transport.userTexts.count
            XCTAssertEqual(count, 1, "Physical Double-Escape during hold must abort cleanly without sending Round 2")
        }

        // --- Subcase B: Rapid keyboard gameplay continues immediately without holding ---
        do {
            let transport = SharedMockRealtimeTransport()
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Game", bundleID: "com.test.game", pid: 700) },
                    pressKeysAction: { _, _ in true },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 7000 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            session.continuationSpeechHoldTimeoutMsForTesting = 1_800

            session.dispatchEventForTesting(.userTranscript("Play game", isFinal: true), telemetryUtteranceID: "u_g1")
            let g1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(g1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_g_noise")
            session.dispatchEventForTesting(.assistantTextDelta("press up\npress left\n"))
            session.dispatchEventForTesting(.responseDone)

            let start = CFAbsoluteTimeGetCurrent()
            let g2Sent = await waitUntil { await transport.userTexts.count == 2 }
            XCTAssertTrue(g2Sent)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            XCTAssertLessThan(elapsedMs, 400.0, "Rapid keyboard gameplay continuation must never stall on speech hold")
        }

        // --- Subcase D (Negative control): Active `hold left` (drag in progress) skips continuation speech hold ---
        do {
            let transport = SharedMockRealtimeTransport()
            let state = AppState()
            state.isVoiceActive = true
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Canvas", bundleID: "com.test.canvas", pid: 800) },
                    moveAction: { _ in },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.commandExecutor.settings.postEvents = false
            session.frontmostWindowIDProviderForTesting = { _ in 8000 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            session.continuationSpeechHoldTimeoutMsForTesting = 1_800

            session.dispatchEventForTesting(.userTranscript("Drag slider", isFinal: true), telemetryUtteranceID: "u_hold1")
            let h1Sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(h1Sent)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_hold_followup")
            session.dispatchEventForTesting(.assistantTextDelta("move 200,300\nhold left\nmove 320,300\n"))
            session.dispatchEventForTesting(.responseDone)

            let start = CFAbsoluteTimeGetCurrent()
            let h2Sent = await waitUntil { await transport.userTexts.count == 2 }
            XCTAssertTrue(h2Sent, "Active hold left must bypass speech-coalesce hold so drag never stalls")
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            XCTAssertLessThan(elapsedMs, 400.0, "Active held input must not wait on 1.8s continuation speech hold")
            XCTAssertTrue(session.commandExecutor.state.hasHeldButtons, "Test precondition: left mouse button remains held across continuation")
        }
    }

    func testContinuationSpeechHoldConfigParsesDefaultZeroAndClampedBounds() {
        XCTAssertEqual(EnvConfig.defaultContinuationSpeechHoldMs, 2800.0)
        XCTAssertEqual(EnvConfig(values: [:]).continuationSpeechHoldMs, 2800.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CONTINUATION_SPEECH_HOLD_MS": "0"]).continuationSpeechHoldMs, 0.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CONTINUATION_SPEECH_HOLD_MS": "1500"]).continuationSpeechHoldMs, 1500.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CONTINUATION_SPEECH_HOLD_MS": "99999"]).continuationSpeechHoldMs, 5000.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CONTINUATION_SPEECH_HOLD_MS": "-50"]).continuationSpeechHoldMs, 0.0)
    }

    // MARK: - Issue #193: Post-Enter UI Settle Wait Before Continuation Screenshot

    @MainActor
    func testPostEnterSettleFiresForEnterAndReturnSkippedForStopSleepSpotlightAndInterruptible() async throws {
        // 1. Pure predicate unit checks (positive & negative controls).
        XCTAssertTrue(DesktopSession.isPostEnterSettleCommitKey("enter"))
        XCTAssertTrue(DesktopSession.isPostEnterSettleCommitKey("return"))
        XCTAssertTrue(DesktopSession.isPostEnterSettleCommitKey("cmd+enter"))
        XCTAssertTrue(DesktopSession.isPostEnterSettleCommitKey("cmd+return"))
        XCTAssertFalse(DesktopSession.isPostEnterSettleCommitKey("shift+enter"))
        XCTAssertFalse(DesktopSession.isPostEnterSettleCommitKey("tab"))
        XCTAssertFalse(DesktopSession.isPostEnterSettleCommitKey("escape"))

        let textCmd = SkydiveAppEvent.Command(kind: .text, rawLine: "text 新年快乐", text: "新年快乐")
        let enterCmd = SkydiveAppEvent.Command(kind: .press, rawLine: "press enter", keyToken: "enter")
        let returnCmd = SkydiveAppEvent.Command(kind: .press, rawLine: "press return", keyToken: "return")
        let stopCmd = SkydiveAppEvent.Command(kind: .stop, rawLine: "stop")
        let sleepCmd = SkydiveAppEvent.Command(kind: .sleep, rawLine: "sleep 500", durationMs: 500)
        let spotlightCmd = SkydiveAppEvent.Command(kind: .hotkey, rawLine: "hotkey spotlight", hotkeyName: "spotlight")

        XCTAssertTrue(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [textCmd, enterCmd]))
        XCTAssertTrue(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [textCmd, returnCmd]))
        XCTAssertFalse(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [textCmd, enterCmd, stopCmd]), "Must skip when followed by stop")
        XCTAssertFalse(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [textCmd, enterCmd, sleepCmd]), "Must skip when followed by explicit sleep")
        XCTAssertFalse(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [spotlightCmd, textCmd, enterCmd]), "Must skip for Spotlight launch batch")
        XCTAssertFalse(DesktopSession.shouldApplyPostEnterSettle(executedCommands: [textCmd, enterCmd], isSpotlightContext: true), "Must skip when Spotlight context is active")

        // EnvConfig parsing for SKYDIVE_POST_ENTER_SETTLE_MS (default 350ms, 0 disables, clamped to 2000ms).
        XCTAssertEqual(EnvConfig.defaultPostEnterSettleMs, 350.0)
        XCTAssertEqual(EnvConfig(values: [:]).postEnterSettleMs, 350.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_POST_ENTER_SETTLE_MS": "0"]).postEnterSettleMs, 0.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_POST_ENTER_SETTLE_MS": "420"]).postEnterSettleMs, 420.0)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_POST_ENTER_SETTLE_MS": "9999"]).postEnterSettleMs, 2000.0)

        let frame = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )

        // 2. End-to-end: `text 新年快乐\npress enter\n` waits 350ms (defaultPostEnterSettleNs) BEFORE capturing continuation screenshot!
        do {
            let transport = SharedMockRealtimeTransport()
            let recordedSleepsNs = SharedLockedBox<[UInt64]>([])
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 601) },
                    textAction: { _ in (true, nil) },
                    pressKeysAction: { _, _ in true },
                    postActionSleep: { ns in recordedSleepsNs.mutate { $0.append(ns) } }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 6010 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }

            session.submitTextPrompt("给玉玲发新年快乐")
            let sent1 = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(sent1)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("text 新年快乐\npress enter\n"))
            session.dispatchEventForTesting(.responseDone)

            let sent2 = await waitUntil(timeoutSeconds: 3.0) { await transport.userTexts.count == 2 }
            XCTAssertTrue(sent2)
            XCTAssertTrue(
                recordedSleepsNs.value.contains(DesktopSession.defaultPostEnterSettleNs),
                "Expected 350ms post-Enter settle wait before continuation capture; recorded sleeps: \(recordedSleepsNs.value)"
            )
        }

        // 3. End-to-end negative controls: skipped when followed by `sleep` OR followed by `stop`!
        do {
            let transport = SharedMockRealtimeTransport()
            let recordedSleepsNs = SharedLockedBox<[UInt64]>([])
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 602) },
                    textAction: { _ in (true, nil) },
                    pressKeysAction: { _, _ in true },
                    postActionSleep: { ns in recordedSleepsNs.mutate { $0.append(ns) } }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 6020 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }

            // Followed by explicit `sleep 200` -> no extra 350ms post-Enter settle wait.
            session.submitTextPrompt("发消息后等一下")
            let sent1 = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(sent1)
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("text 新年快乐\npress enter\nsleep 200\n"))
            session.dispatchEventForTesting(.responseDone)
            let sent2 = await waitUntil(timeoutSeconds: 3.0) { await transport.userTexts.count == 2 }
            XCTAssertTrue(sent2)
            XCTAssertFalse(
                recordedSleepsNs.value.contains(DesktopSession.defaultPostEnterSettleNs),
                "Explicit trailing sleep must skip post-Enter 350ms settle; recorded: \(recordedSleepsNs.value)"
            )

            // Followed by `stop` -> completes cleanly with no post-Enter settle wait or continuation.
            recordedSleepsNs.value = []
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press enter\nstop\n"))
            session.dispatchEventForTesting(.responseDone)
            let finished = await waitUntil { session.state.phase == .idle }
            XCTAssertTrue(finished)
            XCTAssertFalse(
                recordedSleepsNs.value.contains(DesktopSession.defaultPostEnterSettleNs),
                "Trailing stop must skip post-Enter 350ms settle"
            )
        }

        // 4. End-to-end real-clock cancellation: interrupting during the post-Enter settle wait aborts immediately (< 120ms)!
        do {
            let transport = SharedMockRealtimeTransport()
            let captureCount = SharedLockedBox(0)
            let enterExecuted = SharedLockedBox(false)
            let session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: TelemetryLogger(enabledOverride: false),
                environment: DesktopEnvironment(
                    captureFrame: { _ in
                        captureCount.mutate { $0 += 1 }
                        return frame
                    },
                    frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 603) },
                    pressKeysAction: { _, _ in
                        enterExecuted.value = true
                        return true
                    }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 6030 }
            session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
            // Use a 600ms injectable settle window so real-clock interruption is decisively measurable.
            session.postEnterSettleNs = 600_000_000

            session.submitTextPrompt("测试中断 Enter 稳定等待")
            let sent1 = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(sent1)
            XCTAssertEqual(captureCount.value, 1)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            session.dispatchEventForTesting(.responseDone)

            let ranEnter = await waitUntil { enterExecuted.value }
            XCTAssertTrue(ranEnter)
            try? await Task.sleep(nanoseconds: 40_000_000)

            let interruptAt = CFAbsoluteTimeGetCurrent()
            session.interrupt(playCue: false)
            let interruptElapsedMs = (CFAbsoluteTimeGetCurrent() - interruptAt) * 1000.0
            XCTAssertLessThan(interruptElapsedMs, 120.0, "Interrupt during post-Enter settle must wake immediately")
            try? await Task.sleep(nanoseconds: 100_000_000)
            let reqCount = await transport.userTexts.count
            XCTAssertEqual(reqCount, 1, "Interrupted post-Enter settle must never capture or dispatch continuation")
            XCTAssertEqual(captureCount.value, 1)
        }
    }
}
