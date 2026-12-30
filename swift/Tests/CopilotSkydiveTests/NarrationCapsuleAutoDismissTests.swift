import AppKit
import CoreGraphics
import Foundation
import SwiftUI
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

    // MARK: - 6. Click-Through Main Panel, Pill Hit-Test & Tiny 24×24 Hover Close Panel (P1 #2)

    func testPillHitTestExcludesTrailingMetaballOverhangAndAnchors24ptCloseButton() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 912)
        let pillSize = CGSize(width: 240, height: 40)
        let panelFrame = NarrationCapsuleLayout.panelFrame(pillSize: pillSize, visibleFrame: visibleFrame)
        let pillRect = NarrationCapsuleLayout.pillScreenRect(
            panelFrame: panelFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )
        let closeFrame = NarrationCapsuleLayout.closeButtonFrame(
            forPillRect: pillRect,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(pillRect.width, pillSize.width, accuracy: 0.1)
        XCTAssertEqual(pillRect.height, pillSize.height, accuracy: 0.1)
        XCTAssertEqual(closeFrame.width, 24.0, accuracy: 0.1)
        XCTAssertEqual(closeFrame.height, 24.0, accuracy: 0.1)

        // Inside the visible pill -> hovering
        XCTAssertTrue(
            NarrationCapsuleLayout.isPointerHovering(
                appKitPoint: CGPoint(x: pillRect.midX, y: pillRect.midY),
                pillRect: pillRect,
                closeButtonFrame: closeFrame,
                isCloseButtonVisible: false
            )
        )

        // Inside the 56pt transparent trailing metaball overhang -> NOT hovering
        let overhangPoint = CGPoint(x: pillRect.maxX + 24.0, y: pillRect.midY)
        XCTAssertTrue(panelFrame.contains(overhangPoint), "Test point must lie inside transparent trailing panel overhang")
        XCTAssertFalse(
            NarrationCapsuleLayout.isPointerHovering(
                appKitPoint: overhangPoint,
                pillRect: pillRect,
                closeButtonFrame: closeFrame,
                isCloseButtonVisible: true
            ),
            "Transparent trailing metaball overhang must never trigger hover"
        )

        // Inside visible close button panel -> hovering
        XCTAssertTrue(
            NarrationCapsuleLayout.isPointerHovering(
                appKitPoint: CGPoint(x: closeFrame.midX, y: closeFrame.midY),
                pillRect: pillRect,
                closeButtonFrame: closeFrame,
                isCloseButtonVisible: true
            )
        )
    }

    @MainActor
    func testMainNarrationPanelIsPermanentlyClickThroughWithSeparate24ptHoverClosePanel() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.test.narration.clickthrough.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let primaryVisible = CGRect(x: 0, y: 70, width: 1512, height: 912)
        let controller = NarrationCapsulePanelController(state: state)
        controller.hoverLeaveGraceNanoseconds = 30_000_000
        controller.visibleFrameOverrideForTesting = { _ in primaryVisible }
        var simulatedMouse = CGPoint(x: 50, y: 50)
        controller.currentMouseLocationForTesting = { simulatedMouse }
        defer { controller.hide() }

        controller.show()
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting, "Main narration panel must ignore mouse events at init")
        XCTAssertFalse(controller.closeButtonPanelIgnoresMouseEventsForTesting, "Close button panel accepts clicks when shown")

        // Publish prose narration and finish streaming -> dwelling
        state.publishProseNarration("Checking the active window.", isStreaming: false)
        for _ in 0..<40 {
            if controller.isCapsuleVisibleForTesting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isCapsuleVisibleForTesting)
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting, "Main narration panel must stay click-through while visible")
        XCTAssertTrue(controller.isHoverMonitorActiveForTesting, "Hover monitor activates while capsule is visible")
        XCTAssertFalse(controller.isCloseButtonVisibleForTesting)

        let pillRect = controller.currentPillScreenRectForTesting()

        // Pointer in trailing overhang does NOT hover or show close panel
        simulatedMouse = CGPoint(x: pillRect.maxX + 24.0, y: pillRect.midY)
        controller.evaluateHoverForTesting(at: simulatedMouse)
        XCTAssertFalse(controller.isHoveringForTesting)
        XCTAssertFalse(controller.isCloseButtonVisibleForTesting)

        // Pointer enters pill rect -> hover pauses countdown & shows tiny 24×24 close button panel
        simulatedMouse = CGPoint(x: pillRect.midX, y: pillRect.midY)
        controller.evaluateHoverForTesting(at: simulatedMouse)
        XCTAssertTrue(controller.isHoveringForTesting)
        XCTAssertTrue(controller.isCloseButtonVisibleForTesting)
        XCTAssertEqual(controller.closeButtonPanelFrameForTesting.size, CGSize(width: 24, height: 24))
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting, "Main narration panel must stay click-through even while hovering")

        // Pointer leaves both pill and close panel -> grace hides close button and resumes auto-dismiss
        simulatedMouse = CGPoint(x: 10, y: 10)
        controller.evaluateHoverForTesting(at: simulatedMouse)
        for _ in 0..<40 {
            if !controller.isHoveringForTesting && !controller.isCloseButtonVisibleForTesting { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertFalse(controller.isHoveringForTesting)
        XCTAssertFalse(controller.isCloseButtonVisibleForTesting)

        // Re-enter pill, then click manual close `×` -> 67ms activeInterrupt wipe, hides close panel, stops monitor
        simulatedMouse = CGPoint(x: pillRect.midX, y: pillRect.midY)
        controller.evaluateHoverForTesting(at: simulatedMouse)
        XCTAssertTrue(controller.isCloseButtonVisibleForTesting)

        controller.triggerManualCloseForTesting()
        XCTAssertEqual(controller.activeExitKindForTesting, .activeInterrupt)
        XCTAssertFalse(controller.isCloseButtonVisibleForTesting)
        XCTAssertFalse(controller.isHoverMonitorActiveForTesting)
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting)
    }

    // MARK: - 7. Multi-Display Targeting via `state.activeCapturedDisplayID` (P1 #3)

    @MainActor
    func testMultiDisplayTargetingPrefersActiveCapturedDisplayOverMouseScreen() async throws {
        let primary = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874),
            displayID: 101
        )
        let secondary = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: 40, width: 1920, height: 1015),
            displayID: 202
        )
        let screens = [primary, secondary]

        // Physical mouse sits on primary display (101), but captured display is secondary (202) -> resolves secondary.
        let resolvedSecondary = NarrationCapsuleLayout.targetVisibleFrame(
            preferredDisplayID: 202,
            mouseLocation: CGPoint(x: 300, y: 300),
            screens: screens,
            mainScreenIndex: 0
        )
        XCTAssertEqual(resolvedSecondary, secondary.visibleFrame)

        // When activeCapturedDisplayID is 0 -> falls back to physical mouse screen (primary).
        let fallbackPrimary = NarrationCapsuleLayout.targetVisibleFrame(
            preferredDisplayID: 0,
            mouseLocation: CGPoint(x: 300, y: 300),
            screens: screens,
            mainScreenIndex: 1
        )
        XCTAssertEqual(fallbackPrimary, primary.visibleFrame)

        // Live NarrationCapsulePanelController relocates cleanly when state.activeCapturedDisplayID changes.
        _ = NSApplication.shared
        let suiteName = "skydive.test.narration.multidisplay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        state.activeCapturedDisplayID = 101

        let controller = NarrationCapsulePanelController(state: state)
        controller.visibleFrameOverrideForTesting = { displayID in
            if displayID == 202 { return secondary.visibleFrame }
            return primary.visibleFrame
        }
        defer { controller.hide() }

        controller.show()
        state.publishProseNarration("Scanning workspace.", isStreaming: false)
        for _ in 0..<40 {
            if controller.isCapsuleVisibleForTesting && primary.visibleFrame.contains(controller.currentPillScreenRectForTesting()) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(primary.visibleFrame.contains(controller.currentPillScreenRectForTesting()))

        // Switch captured display to secondary (202) -> narration panel relocates to secondary visibleFrame
        state.activeCapturedDisplayID = 202
        for _ in 0..<40 {
            if secondary.visibleFrame.contains(controller.currentPillScreenRectForTesting()) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let relocatedPill = controller.currentPillScreenRectForTesting()
        XCTAssertTrue(
            secondary.visibleFrame.contains(relocatedPill),
            "Narration capsule must relocate to secondary display when activeCapturedDisplayID changes"
        )
        XCTAssertEqual(relocatedPill.midX, secondary.visibleFrame.midX, accuracy: 2.0)
        XCTAssertEqual(
            relocatedPill.minY,
            secondary.visibleFrame.minY + NarrationCapsuleLayout.bottomOffsetAboveVisibleFrame,
            accuracy: 2.0
        )
    }

    // MARK: - 8. Latest-Line In-Place Replacement in `DesktopSession` (P1 #4)

    @MainActor
    func testDesktopSessionMultipleProseLinesReplaceStreamingAnswerInPlaceWithoutStacking() async throws {
        actor NoopTransport: RealtimeTransport {
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {}
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        let suiteName = "skydive.test.narration.inplace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: NoopTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            moveActionHook: { _ in },
            frontmostAppHook: { ("Finder", "com.apple.finder", 101) },
            postActionSleepHook: { _ in }
        )

        session.dispatchEventForTesting(.responseCreated)

        // First prose line
        session.dispatchEventForTesting(.assistantTextDelta("  Checking the window.  \nmove 200,200\n"))
        XCTAssertEqual(state.streamingAnswer, "Checking the window.")
        XCTAssertTrue(state.streamingAnswerIsProse)
        XCTAssertTrue(state.isStreamingAnswer)
        let rev1 = state.streamingAnswerRevision
        XCTAssertGreaterThan(rev1, 0)

        // Second prose line in the same turn replaces in-place (no newline stacking)
        session.dispatchEventForTesting(.assistantTextDelta("Focusing the search field.\n"))
        XCTAssertEqual(state.streamingAnswer, "Focusing the search field.")
        XCTAssertFalse(state.streamingAnswer.contains("\n"), "Narration capsule must replace in-place without multi-line stacking")
        XCTAssertTrue(state.streamingAnswerIsProse)
        let rev2 = state.streamingAnswerRevision
        XCTAssertGreaterThan(rev2, rev1)

        // Third prose line in the same turn replaces again
        session.dispatchEventForTesting(.assistantTextDelta("Applying the filter.\nstop\n"))
        XCTAssertEqual(state.streamingAnswer, "Applying the filter.")
        XCTAssertFalse(state.streamingAnswer.contains("\n"))
        XCTAssertGreaterThan(state.streamingAnswerRevision, rev2)

        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if !state.isStreamingAnswer && !session.isCommandRunnerActive { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(state.streamingAnswer, "Applying the filter.")
        XCTAssertFalse(state.isStreamingAnswer)
    }

    // MARK: - 9. Issue #17: Inline Prose + Command Splitting & Prompt Newline Hardening

    func testReplyStreamParserSplitsConcatenatedProseAndCanonicalCommands() {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)

        let cases: [(line: String, expectedProse: String, expectedKind: SkydiveAppEvent.Command.Kind, expectedRaw: String)] = [
            ("我先打开应用。hotkey spotlight", "我先打开应用。", .hotkey, "hotkey spotlight"),
            ("我先打开应用。 hotkey spotlight", "我先打开应用。", .hotkey, "hotkey spotlight"),
            ("Checking now. move 400,200", "Checking now.", .move, "move 400,200"),
            ("Opening now. move 400,200", "Opening now.", .move, "move 400,200"),
            ("Done！stop", "Done！", .stop, "stop"),
            ("完成。clear", "完成。", .annotationsClear, "clear"),
            ("检查界面：inspect", "检查界面：", .inspect, "inspect"),
            ("松开按键。release", "松开按键。", .release, "release"),
            ("点这里！click", "点这里！", .click, "click"),
            ("结束？hangup", "结束？", .hangup, "hangup"),
            ("正在打开应用 hotkey spotlight", "正在打开应用", .hotkey, "hotkey spotlight"),
            ("Ready! press enter", "Ready!", .press, "press enter"),
            ("Clicking target: click left", "Clicking target:", .click, "click left"),
            ("Waiting briefly. sleep 250", "Waiting briefly.", .sleep, "sleep 250"),
            ("Typing query. text Notes", "Typing query.", .text, "text Notes"),
            ("我先打开应用。text Notes", "我先打开应用。", .text, "text Notes"),
            ("现在输入：text Notes", "现在输入：", .text, "text Notes"),
            ("标注结果。ink text1 white 20 400,200:Done.", "标注结果。", .ink, "ink text1 white 20 400,200:Done."),
            ("Highlighting target. box 100,100,400,300 red id target", "Highlighting target.", .box, "box 100,100,400,300 red id target"),
        ]

        for entry in cases {
            let items = parser.feed("\(entry.line)\n")
            XCTAssertEqual(items.count, 2, "Expected [.proseLine, .command] for '\(entry.line)', got \(items)")
            guard items.count == 2 else { continue }
            XCTAssertEqual(items[0], .proseLine(entry.expectedProse), "Prose mismatch for '\(entry.line)'")
            if case .command(let cmd) = items[1] {
                XCTAssertEqual(cmd.kind, entry.expectedKind, "Command kind mismatch for '\(entry.line)'")
                XCTAssertEqual(cmd.rawLine, entry.expectedRaw, "rawLine mismatch for '\(entry.line)'")
            } else {
                XCTFail("Expected .command at index 1 for '\(entry.line)', got \(items[1])")
            }
        }
    }

    func testReplyStreamParserDoesNotFalselySplitNormalEnglishOrChineseProse() {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)

        let normalProseLines: [String] = [
            "Please wait a moment.",
            "Please wait.",
            "Click the button below.",
            "Click here to open.",
            "Press enter to continue.",
            "Please stop here.",
            "I will stop now.",
            "I will stop after this.",
            "I will wait for you.",
            "Checking: text field is empty.",
            "Done. stop",
            "Ready? clear",
            "Step 1. Text me later.",
            "Please click left.",
            "请稍等一下，我来检查。",
            "请点击按钮继续。",
            "正在检查 text 输入框。",
            "未找到 text 字段。",
            "检查一下；text 输入框。",
        ]

        for line in normalProseLines {
            XCTAssertNil(
                DesktopCommandSyntax.splitInlineProseAndCommand(line, pictureBounds: bounds),
                "Normal prose must not split: '\(line)'"
            )
            let items = parser.feed("\(line)\n")
            XCTAssertEqual(items, [.proseLine(line)], "Normal prose must remain untouched .proseLine: '\(line)'")
        }
    }

    @MainActor
    func testDesktopSessionExecutesInlineSplitCommandWithoutLeakingCommandIntoNarrationCapsule() async throws {
        actor NoopTransport: RealtimeTransport {
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {}
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        final class ExecutionLog: @unchecked Sendable {
            private let lock = NSLock()
            var records: [ToolExecutionRecord] = []
            func record(_ rec: ToolExecutionRecord) {
                lock.lock()
                records.append(rec)
                lock.unlock()
            }
            func snapshot() -> [ToolExecutionRecord] {
                lock.lock()
                defer { lock.unlock() }
                return records
            }
        }

        let log = ExecutionLog()
        let suiteName = "skydive.test.issue17.inline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: NoopTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            frontmostAppHook: { ("Terminal", "com.apple.Terminal", 101) },
            textActionHook: { _ in (true, nil) },
            pressKeysActionHook: { _, _ in true },
            postActionSleepHook: { _ in },
            symbolicShortcutHook: { name in (true, "Triggered \(name)") }
        )
        session.onToolExecuted = { rec in
            log.record(rec)
        }

        let wire = """
        我先打开应用。hotkey spotlight
        sleep 250
        text Notes
        press enter
        stop
        """
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(wire + "\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<100 {
            if !session.isCommandRunnerActive && !state.isStreamingAnswer && log.snapshot().count >= 5 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let recs = log.snapshot()
        XCTAssertEqual(state.streamingAnswer, "我先打开应用。", "Raw command text must never leak into narration capsule")
        XCTAssertFalse(state.streamingAnswer.contains("hotkey"))
        XCTAssertEqual(
            recs.map(\.name),
            ["hotkey", "sleep", "text", "press", "stop"],
            "Split hotkey command must execute before subsequent sleep + text + press enter + stop"
        )
        XCTAssertTrue(recs.allSatisfy(\.ok), "All commands must succeed")
        XCTAssertTrue(recs.first?.argumentsJSON.contains("spotlight") == true)
    }

    func testSystemPromptEnforcesNarrationNewlineAndIncludesAppAgnosticExample() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .reply)
        )
        XCTAssertTrue(prompt.contains("emit executable action lines FIRST"))
        XCTAssertTrue(prompt.contains("NEVER emit natural-language narration before the first action command"))
        XCTAssertTrue(prompt.contains("own separate line followed by a newline"))
        XCTAssertTrue(prompt.contains("NEVER place a command on the same line as narration"))
        XCTAssertTrue(
            prompt.contains("Launch a visible Dock app (1-step Dock click — no `stop`):\nmove 312,571\nclick"),
            "Expected action-first 1-step Dock click example with zero Spotlight fallback or narration noise"
        )
        XCTAssertFalse(
            prompt.contains("Opening the app.\nmove 312,571"),
            "Action-first prompt must not teach putting progress narration before the first executable action command"
        )
        let replyFirst = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .reply, replyActionOrder: .replyBeforeAction)
        )
        XCTAssertTrue(
            replyFirst.contains("Launch a visible Dock app (1-step Dock click — no `stop`):\nOpening the app.\nmove 312,571\nclick")
        )

        let disallowedAppNames = ["Teams", "Slack", "Outlook", "WeChat", "Messages", "WhatsApp"]
        for appName in disallowedAppNames {
            XCTAssertFalse(
                prompt.localizedCaseInsensitiveContains(appName),
                "System prompt must remain app-agnostic and not mention \(appName)"
            )
        }
    }

    // MARK: - 10. Issue #20: Dark/Light Backdrop Auto-Contrast on Bottom Narration Capsule

    private func makeSolidBackdropImage(r: CGFloat, g: CGFloat, b: CGFloat, width: Int = 200, height: Int = 100) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeCapturedTestFrame(cgImage: CGImage) -> CapturedFrame {
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 800,
            imageWidth: 1280,
            imageHeight: 800
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: Data(),
            geometry: geometry,
            thumbnail: [],
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    func testNarrationCapsuleAppearanceAndBackdropContrastResolver() throws {
        XCTAssertEqual(BackdropContrastResolver.narrationCapsuleNormalizedAnchor, CGPoint(x: 0.46, y: 0.82))

        let darkImg = try makeSolidBackdropImage(r: 0.0, g: 0.0, b: 0.0)
        let lightImg = try makeSolidBackdropImage(r: 1.0, g: 1.0, b: 1.0)

        XCTAssertTrue(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: darkImg),
            "Dark backdrop (#000000) must select light (white) narration pill"
        )
        XCTAssertFalse(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: lightImg),
            "Light backdrop (#FFFFFF) must select dark (black) narration pill"
        )
        XCTAssertFalse(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: nil),
            "Missing backdrop must default to dark (black) narration pill"
        )

        // Verify y=0.82...0.86 samples the dark window above a bright Dock strip at the bottom 10%
        let width = 200
        let height = 100
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        // CoreGraphics context origin is bottom-left: fill bottom 10% (y=0..<10 in CG = top-left y=0.90...1.00) white, rest black.
        ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 10, width: width, height: 90))
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 10))
        let darkWindowWithLightDock = try XCTUnwrap(ctx.makeImage())
        XCTAssertTrue(
            BackdropContrastResolver.resolveNarrationUsesLightPill(backdropImage: darkWindowWithLightDock),
            "Anchor at y=0.82 must sample the dark window above a bright bottom Dock strip"
        )

        let lightPill = NarrationCapsuleAppearance.resolve(usesLightPill: true)
        XCTAssertTrue(lightPill.usesLightPill)
        XCTAssertEqual(lightPill.pillFillColor, .white)
        XCTAssertEqual(lightPill.textColor, .black)
        XCTAssertEqual(lightPill.dotHoleColor, .black)

        let darkPill = NarrationCapsuleAppearance.resolve(usesLightPill: false)
        XCTAssertFalse(darkPill.usesLightPill)
        XCTAssertEqual(darkPill.pillFillColor, .black)
        XCTAssertEqual(darkPill.textColor, .white)
        XCTAssertEqual(darkPill.dotHoleColor, .white)
    }

    @MainActor
    func testDesktopSessionAndNarrationCapsuleAdaptContrastForDarkAndLightBackdropsWithoutMidSentenceFlicker() async throws {
        actor NoopTransport: RealtimeTransport {
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {}
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        _ = NSApplication.shared
        let suiteName = "skydive.test.issue20.contrast.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let primaryVisible = CGRect(x: 0, y: 70, width: 1512, height: 912)
        let controller = NarrationCapsulePanelController(state: state)
        controller.visibleFrameOverrideForTesting = { _ in primaryVisible }
        defer { controller.hide() }
        controller.show()

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: NoopTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            frontmostAppHook: { ("Terminal", "com.apple.Terminal", 101) },
            postActionSleepHook: { _ in }
        )

        let darkFrame = makeCapturedTestFrame(cgImage: try makeSolidBackdropImage(r: 0.0, g: 0.0, b: 0.0))
        let lightFrame = makeCapturedTestFrame(cgImage: try makeSolidBackdropImage(r: 1.0, g: 1.0, b: 1.0))

        // 1. Over pure black (#000000) backdrop -> white pill + black text
        session.setLatestFrameForTesting(darkFrame)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("Scanning dark terminal.\n"))

        XCTAssertTrue(state.narrationUsesLightPill)
        for _ in 0..<40 {
            if controller.isCapsuleVisibleForTesting && controller.usesLightPillForTesting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.usesLightPillForTesting)
        XCTAssertTrue(controller.closeButtonUsesLightPillForTesting)

        // 2. Updating backdrop mid-sentence does NOT flicker the already-published revision
        session.setLatestFrameForTesting(lightFrame)
        XCTAssertTrue(state.narrationUsesLightPill)
        XCTAssertTrue(controller.usesLightPillForTesting)

        // 3. New narration sentence over pure white (#FFFFFF) backdrop -> black pill + white text
        session.dispatchEventForTesting(.assistantTextDelta("Checking light document.\nstop\n"))
        XCTAssertFalse(state.narrationUsesLightPill)
        for _ in 0..<40 {
            if !controller.usesLightPillForTesting && !controller.closeButtonUsesLightPillForTesting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(controller.usesLightPillForTesting)
        XCTAssertFalse(controller.closeButtonUsesLightPillForTesting)
    }
}
