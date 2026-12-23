import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class NarrationCapsuleAutoDismissTests: XCTestCase {

    // MARK: - 1. Dwell Duration Policy

    func testDwellDurationWithFormalVisualAnswerMatchesDetachedDotCyclePlusGrace() {
        let policy = NarrationAutoDismissPolicy.default

        // Default InkTextPillTiming post-stream detached-dot cycle = 0.15 + 1.10 + 0.15 = 1.40s
        XCTAssertEqual(policy.postStreamDotCycleDuration, 1.40, accuracy: 0.0001)
        // + 0.80s grace = 2.20s total post-stream dwell
        XCTAssertEqual(policy.visualAnswerTotalDwell, 2.20, accuracy: 0.0001)

        let dwellFinished = policy.dwellDuration(
            characterCount: 18,
            hasFormalVisualAnswer: true,
            isTurnContinuing: false
        )
        XCTAssertEqual(dwellFinished, 2.20, accuracy: 0.0001)

        let dwellContinuing = policy.dwellDuration(
            characterCount: 180,
            hasFormalVisualAnswer: true,
            isTurnContinuing: true
        )
        XCTAssertEqual(dwellContinuing, 2.20, accuracy: 0.0001)
    }

    func testDwellDurationForActionOnlyTurnIsAdaptiveAndClampedBetween2_5And4_5Seconds() {
        let policy = NarrationAutoDismissPolicy.default

        // Very short narration clamps to minimum 2.5s
        XCTAssertEqual(
            policy.dwellDuration(characterCount: 0, hasFormalVisualAnswer: false, isTurnContinuing: false),
            2.50,
            accuracy: 0.0001
        )

        // Typical short narration: "Opening 2048." (13 chars) -> 2.5 + 13 * 0.04 = 3.02s
        let shortText = "Opening 2048."
        XCTAssertEqual(
            policy.dwellDuration(characterCount: shortText.count, hasFormalVisualAnswer: false, isTurnContinuing: false),
            2.50 + Double(shortText.count) * 0.04,
            accuracy: 0.0001
        )

        // Medium narration (35 chars) -> 2.5 + 1.4 = 3.90s
        XCTAssertEqual(
            policy.dwellDuration(characterCount: 35, hasFormalVisualAnswer: false, isTurnContinuing: false),
            3.90,
            accuracy: 0.0001
        )

        // Long narration (>= 50 chars) clamps to maximum 4.5s
        XCTAssertEqual(
            policy.dwellDuration(characterCount: 50, hasFormalVisualAnswer: false, isTurnContinuing: false),
            4.50,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            policy.dwellDuration(characterCount: 180, hasFormalVisualAnswer: false, isTurnContinuing: false),
            4.50,
            accuracy: 0.0001
        )
    }

    func testDwellDurationForMidTaskContinuingTurnEnforces4_5SecondHardCap() {
        let policy = NarrationAutoDismissPolicy.default

        let shortMidTask = policy.dwellDuration(
            characterCount: 12,
            hasFormalVisualAnswer: false,
            isTurnContinuing: true
        )
        let longMidTask = policy.dwellDuration(
            characterCount: 200,
            hasFormalVisualAnswer: false,
            isTurnContinuing: true
        )
        XCTAssertEqual(shortMidTask, 4.50, accuracy: 0.0001)
        XCTAssertEqual(longMidTask, 4.50, accuracy: 0.0001)
    }

    // MARK: - 2. Dual Exit Animation Evaluation

    func testNaturalTimeoutExitEvaluates220msFadeBlurAndSlightShrink() {
        let policy = NarrationAutoDismissPolicy.default
        XCTAssertEqual(policy.exitDuration(for: .naturalTimeout), 0.220, accuracy: 0.0001)

        let start = policy.evaluateExit(kind: .naturalTimeout, elapsed: 0.0)
        XCTAssertEqual(start.kind, .naturalTimeout)
        XCTAssertEqual(start.opacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(start.blurRadius, 0.0, accuracy: 0.0001)
        XCTAssertEqual(start.scale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(start.wipeProgress, 0.0, accuracy: 0.0001)
        XCTAssertFalse(start.isComplete)

        let mid = policy.evaluateExit(kind: .naturalTimeout, elapsed: 0.110)
        // Ease-out quad at p = 0.5 -> eased = 0.75
        XCTAssertEqual(mid.opacity, 0.25, accuracy: 0.001)
        XCTAssertEqual(mid.blurRadius, 3.0, accuracy: 0.01)
        XCTAssertEqual(mid.scale, 0.97, accuracy: 0.001)
        XCTAssertEqual(mid.wipeProgress, 0.0, accuracy: 0.0001)
        XCTAssertFalse(mid.isComplete)

        let end = policy.evaluateExit(kind: .naturalTimeout, elapsed: 0.220)
        XCTAssertEqual(end.opacity, 0.0, accuracy: 0.0001)
        XCTAssertEqual(end.blurRadius, 4.0, accuracy: 0.0001)
        XCTAssertEqual(end.scale, 0.96, accuracy: 0.0001)
        XCTAssertEqual(end.wipeProgress, 0.0, accuracy: 0.0001)
        XCTAssertTrue(end.isComplete)
    }

    func testActiveInterruptExitEvaluates67msLeftToRightWipeMaskSweep() {
        let policy = NarrationAutoDismissPolicy.default
        XCTAssertEqual(policy.exitDuration(for: .activeInterrupt), 0.067, accuracy: 0.0001)

        let start = policy.evaluateExit(kind: .activeInterrupt, elapsed: 0.0)
        XCTAssertEqual(start.kind, .activeInterrupt)
        XCTAssertEqual(start.opacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(start.blurRadius, 0.0, accuracy: 0.0001)
        XCTAssertEqual(start.scale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(start.wipeProgress, 0.0, accuracy: 0.0001)
        XCTAssertFalse(start.isComplete)

        let mid = policy.evaluateExit(kind: .activeInterrupt, elapsed: 0.0335)
        XCTAssertEqual(mid.wipeProgress, 0.5, accuracy: 0.01)
        XCTAssertEqual(mid.opacity, 1.0, accuracy: 0.0001)
        XCTAssertFalse(mid.isComplete)

        let end = policy.evaluateExit(kind: .activeInterrupt, elapsed: 0.067)
        XCTAssertEqual(end.wipeProgress, 1.0, accuracy: 0.0001)
        XCTAssertTrue(end.isComplete)

        // Verify LeftToRightWipeMask clips monotonically from left to right
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 40)
        let fullRect = LeftToRightWipeMask(progress: start.wipeProgress).path(in: bounds).boundingRect
        let halfRect = LeftToRightWipeMask(progress: mid.wipeProgress).path(in: bounds).boundingRect
        let emptyRect = LeftToRightWipeMask(progress: end.wipeProgress).path(in: bounds).boundingRect

        XCTAssertEqual(fullRect.minX, 0, accuracy: 0.1)
        XCTAssertEqual(fullRect.width, 300, accuracy: 0.1)
        XCTAssertEqual(halfRect.minX, 150, accuracy: 3.0)
        XCTAssertEqual(halfRect.width, 150, accuracy: 3.0)
        XCTAssertEqual(emptyRect.width, 0, accuracy: 0.1)
    }

    // MARK: - 3. State Machine: Hover Pause/Resume, In-Place Replacement, Active Interrupts

    func testHoverPausesAutoDismissAndLeaveResumesWith0_8SecondGrace() {
        var machine = NarrationCapsuleStateMachine()

        machine.receiveNarration(
            "Opening 2048.",
            isStreaming: true,
            hasFormalVisualAnswer: false,
            isTurnContinuing: false,
            now: 10.0
        )
        XCTAssertEqual(machine.phase, .streaming(text: "Opening 2048."))
        XCTAssertNil(machine.nextScheduledDeadline)

        machine.completeStream(hasFormalVisualAnswer: false, isTurnContinuing: false, now: 10.5)
        // Adaptive dwell for 13 chars = 3.02s -> deadline 13.52
        XCTAssertEqual(machine.phase, .dwelling(text: "Opening 2048.", deadline: 13.52))

        // Hover pauses countdown completely
        machine.setHovering(true, now: 11.0)
        XCTAssertEqual(machine.phase, .hoverPaused(text: "Opening 2048."))
        XCTAssertNil(machine.nextScheduledDeadline)

        // Even far past original deadline, capsule stays visible while hovered
        machine.advance(to: 25.0)
        XCTAssertEqual(machine.phase, .hoverPaused(text: "Opening 2048."))

        // Leaving hover resumes with 0.8s grace
        machine.setHovering(false, now: 25.0)
        XCTAssertEqual(machine.phase, .dwelling(text: "Opening 2048.", deadline: 25.8))

        // Before 0.8s grace expires -> still dwelling
        machine.advance(to: 25.79)
        XCTAssertEqual(machine.phase, .dwelling(text: "Opening 2048.", deadline: 25.8))

        // At 25.8s -> triggers naturalTimeout exit
        machine.advance(to: 25.8)
        XCTAssertEqual(
            machine.phase,
            .exiting(text: "Opening 2048.", kind: .naturalTimeout, startedAt: 25.8)
        )

        // After 220ms exit duration -> hidden
        machine.advance(to: 26.02)
        XCTAssertEqual(machine.phase, .hidden)
        XCTAssertFalse(machine.isVisible)
    }

    func testInPlaceReplacementResetsTimerAndPreservesGenerationWithoutStacking() {
        var machine = NarrationCapsuleStateMachine()

        machine.receiveNarration(
            "Opening Teams.",
            isStreaming: false,
            hasFormalVisualAnswer: false,
            isTurnContinuing: true,
            now: 100.0
        )
        let firstGeneration = machine.generation
        XCTAssertEqual(firstGeneration, 1)
        XCTAssertEqual(machine.phase, .dwelling(text: "Opening Teams.", deadline: 104.5))

        // New narration arrives 3 seconds later while still visible -> replaces in-place & resets timer
        machine.receiveNarration(
            "Searching recent chats.",
            isStreaming: false,
            hasFormalVisualAnswer: false,
            isTurnContinuing: false,
            now: 103.0
        )
        XCTAssertEqual(machine.generation, firstGeneration, "In-place replacement must reuse the active capsule identity")
        let expectedDwell = NarrationAutoDismissPolicy.default.actionOnlyDwell(characterCount: "Searching recent chats.".count)
        XCTAssertEqual(
            machine.phase,
            .dwelling(text: "Searching recent chats.", deadline: 103.0 + expectedDwell)
        )

        // Old 104.5 deadline must NOT dismiss the replaced narration
        machine.advance(to: 104.6)
        XCTAssertEqual(machine.visibleText, "Searching recent chats.")
        XCTAssertNil(machine.activeExit)
    }

    func testActiveInterruptReasonsImmediatelyTrigger67msWipeExit() {
        let reasons: [NarrationInterruptReason] = [
            .newVoiceTurn,
            .newTask,
            .escapeInterrupt,
            .clearCommand,
            .manualClose,
        ]

        for reason in reasons {
            var machine = NarrationCapsuleStateMachine()
            machine.receiveNarration(
                "Opening Notes.",
                isStreaming: false,
                hasFormalVisualAnswer: false,
                isTurnContinuing: false,
                now: 50.0
            )
            machine.setHovering(true, now: 50.5)
            XCTAssertEqual(machine.phase, .hoverPaused(text: "Opening Notes."))

            // Active interrupt overrides even hoverPaused immediately
            machine.triggerActiveInterrupt(reason, now: 51.0)
            XCTAssertEqual(machine.lastInterruptReason, reason)
            XCTAssertEqual(
                machine.phase,
                .exiting(text: "Opening Notes.", kind: .activeInterrupt, startedAt: 51.0)
            )
            XCTAssertEqual(machine.nextScheduledDeadline ?? 0, 51.067, accuracy: 0.0001)

            // Still wiping halfway through 67ms
            machine.advance(to: 51.033)
            XCTAssertTrue(machine.isVisible)

            // Completely hidden at 67ms
            machine.advance(to: 51.067)
            XCTAssertEqual(machine.phase, .hidden)
        }
    }

    func testActiveInterruptUpgradesInProgressNaturalTimeoutExit() {
        var machine = NarrationCapsuleStateMachine()
        machine.receiveNarration(
            "Done.",
            isStreaming: false,
            hasFormalVisualAnswer: true,
            isTurnContinuing: false,
            now: 0.0
        )
        // Visual answer dwell = 2.20s
        machine.advance(to: 2.20)
        XCTAssertEqual(machine.activeExit?.kind, .naturalTimeout)

        // User starts speaking mid-fade -> upgrades immediately to 67ms wipe sweep
        machine.triggerActiveInterrupt(.newVoiceTurn, now: 2.25)
        XCTAssertEqual(machine.activeExit?.kind, .activeInterrupt)
        XCTAssertEqual(machine.activeExit?.startedAt, 2.25)

        machine.advance(to: 2.317)
        XCTAssertEqual(machine.phase, .hidden)
    }

    func testTurnContextUpdateShortensMidTaskDwellWhenVisualAnswerArrives() {
        var machine = NarrationCapsuleStateMachine()
        machine.receiveNarration(
            "Checking calendar.",
            isStreaming: false,
            hasFormalVisualAnswer: false,
            isTurnContinuing: true,
            now: 10.0
        )
        // Initially mid-task hard cap 4.5s -> deadline 14.5
        XCTAssertEqual(machine.phase, .dwelling(text: "Checking calendar.", deadline: 14.5))

        // 0.4s later, turn emits `ink text1` formal visual answer -> deadline tightens to 10.0 + 2.2 = 12.2
        machine.updateTurnContext(hasFormalVisualAnswer: true, isTurnContinuing: false, now: 10.4)
        XCTAssertEqual(machine.phase, .dwelling(text: "Checking calendar.", deadline: 12.2))

        machine.advance(to: 12.2)
        XCTAssertEqual(machine.activeExit?.kind, .naturalTimeout)
    }

    // MARK: - 4. Panel Layout Geometry

    func testPanelLayoutCentersPillHorizontallyAboveDockWithTrailingOverhang() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 912)
        let pillSize = CGSize(width: 220, height: 40)

        let maxW = NarrationCapsuleLayout.maxCapsuleWidth(forVisibleWidth: visibleFrame.width)
        XCTAssertEqual(maxW, 680.0, accuracy: 0.1)

        let smallScreenMaxW = NarrationCapsuleLayout.maxCapsuleWidth(forVisibleWidth: 700)
        XCTAssertEqual(smallScreenMaxW, 540.0, accuracy: 0.1)

        let frame = NarrationCapsuleLayout.panelFrame(pillSize: pillSize, visibleFrame: visibleFrame)
        XCTAssertEqual(
            frame.width,
            ceil(pillSize.width + NarrationCapsuleLayout.leadingPad + NarrationCapsuleLayout.trailingOverhangPad),
            accuracy: 0.1
        )
        XCTAssertEqual(
            frame.height,
            ceil(pillSize.height + NarrationCapsuleLayout.topPad + NarrationCapsuleLayout.bottomPad),
            accuracy: 0.1
        )

        // The pill's own horizontal center (not the asymmetric panel center) aligns with visibleFrame.midX
        let pillCenterX = frame.minX + NarrationCapsuleLayout.leadingPad + pillSize.width * 0.5
        XCTAssertEqual(pillCenterX, visibleFrame.midX, accuracy: 1.0)

        // Pill bottom sits ~68pt above visibleFrame.minY
        let pillBottomY = frame.minY + NarrationCapsuleLayout.bottomPad
        XCTAssertEqual(pillBottomY, visibleFrame.minY + NarrationCapsuleLayout.bottomOffsetAboveVisibleFrame, accuracy: 1.0)
    }

    // MARK: - 5. ReplyStreamParser Prose Narration + Command Interleaving

    func testReplyStreamParserRoutesProseNarrationWhileParsingCommandsCleanly() {
        var parser = DesktopCommandSyntax.ReplyStreamParser()
        let wire = """
        Opening 2048.
        hotkey spotlight
        sleep 250
        text 2048
        press enter
        stop
        """

        var items = parser.feed(wire)
        items.append(contentsOf: parser.finish())

        var proseLines: [String] = []
        var commandKinds: [SkydiveAppEvent.Command.Kind] = []
        var errors: [String] = []

        for item in items {
            switch item {
            case .proseLine(let line):
                proseLines.append(line)
            case .command(let cmd):
                commandKinds.append(cmd.kind)
            case .error(let line, let err):
                errors.append("\(line): \(err)")
            case .patchBlock:
                break
            }
        }

        XCTAssertEqual(proseLines, ["Opening 2048."])
        XCTAssertEqual(commandKinds, [.hotkey, .sleep, .text, .press, .stop])
        XCTAssertTrue(errors.isEmpty, "Unexpected parse errors: \(errors)")
    }
}
