import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Computer Commands Execution Acceleration Tests

final class CommandAccelerationTests: XCTestCase {

    // MARK: 1. Legacy & Non-Canonical Tools Purged (Pure 32-Command Skydive Protocol)

    func testLegacyAndDeprecatedCopilotExtensionVerbsPurged() {
        let supportedNames = Set(SkydiveAppEvent.Command.Kind.allCases.map(\.rawValue))
        XCTAssertEqual(supportedNames.count, 32)

        for purged in [
            "run_actions", "menu_action", "manage_windows", "read_text", "inspect_ui",
            "open_app", "open_url", "say", "done", "drag", "recall_screen", "zoom",
            "type_text", "draw_shape", "clear_shapes"
        ] {
            XCTAssertFalse(supportedNames.contains(purged), "Purged verb '\(purged)' must not be in canonical 32 commands")
        }

        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertFalse(prompt.contains("inspect_ui"))
        XCTAssertFalse(prompt.contains("open_app"))
    }

    // MARK: 2. ClickPacing Overhead Math & Settle Timings

    @MainActor
    func testClickPacingPresetsAndPreClickCursorSleep() {
        let fast = ClickPacing.fast
        XCTAssertGreaterThan(fast.preClickSettleUs, 0)
        XCTAssertGreaterThan(fast.mouseDownHoldUs, 0)
        XCTAssertGreaterThan(fast.interClickDelayUs, 0)
        XCTAssertGreaterThan(fast.postClickSettleUs, 0)

        XCTAssertEqual(
            fast.singleClickOverheadUs,
            fast.preClickSettleUs + fast.mouseDownHoldUs + fast.postClickSettleUs
        )
        XCTAssertEqual(
            fast.doubleClickOverheadUs,
            fast.preClickSettleUs + fast.mouseDownHoldUs * 2 + fast.interClickDelayUs + fast.postClickSettleUs
        )
        XCTAssertGreaterThan(fast.doubleClickOverheadUs, fast.singleClickOverheadUs)
        XCTAssertLessThan(fast.singleClickOverheadUs, 60_000, "Fast single-click overhead should remain snappy (<60ms)")

        XCTAssertGreaterThan(DesktopSession.fastPostActionSettleNs, 0)
        XCTAssertGreaterThan(DesktopSession.windowTransitionSettleNs, DesktopSession.fastPostActionSettleNs)
    }

    // MARK: 3. CursorSpeedPreset 600pt Logarithmic Curve & Linear Drag Interpolation

    func testCursorSpeedPresetsLogarithmicCurveAndLinearDragInterpolation() throws {
        // .fast preset instant-warps when no explicit speed and not dragging
        let fastPlan = CursorMovementPlan.plan(
            distance: 600,
            isDragging: false,
            explicitSpeedPtPerSec: nil,
            preset: .fast
        )
        XCTAssertTrue(fastPlan.isImmediate)
        XCTAssertEqual(fastPlan.steps, 1)

        // .balanced (1200 pt/s @ 600pt -> 0.5s) & .deliberate (650 pt/s @ 600pt -> ~0.923s) smooth-interpolate
        let balancedPlan = CursorMovementPlan.plan(
            distance: 600,
            isDragging: false,
            explicitSpeedPtPerSec: nil,
            preset: .balanced
        )
        XCTAssertFalse(balancedPlan.isImmediate)
        XCTAssertEqual(balancedPlan.durationSeconds, 0.5, accuracy: 0.02)
        XCTAssertGreaterThan(balancedPlan.steps, 5)

        let deliberatePlan = CursorMovementPlan.plan(
            distance: 600,
            isDragging: false,
            explicitSpeedPtPerSec: nil,
            preset: .deliberate
        )
        XCTAssertFalse(deliberatePlan.isImmediate)
        XCTAssertGreaterThan(deliberatePlan.durationSeconds, balancedPlan.durationSeconds)
        XCTAssertEqual(deliberatePlan.durationSeconds, 600.0 / 650.0, accuracy: 0.03)

        // Explicit SPEED >= 1 pt/s uses linear distance / speed even on .fast preset
        let timedDrag = CursorMovementPlan.plan(
            distance: 400,
            isDragging: true,
            explicitSpeedPtPerSec: 800,
            preset: .fast
        )
        XCTAssertFalse(timedDrag.isImmediate)
        XCTAssertEqual(timedDrag.durationSeconds, 0.5, accuracy: 0.02)

        // Waypoint generation reaches exact destination
        let profile = PointerAccelerationProfile(defaultPreset: .balanced)
        let path = try profile.planWaypoints(
            from: CGPoint(x: 100, y: 200),
            to: CGPoint(x: 500, y: 200),
            requestedSpeed: .pointsPerSecond(800),
            isDragging: true
        )
        XCTAssertEqual(path.durationSeconds, 0.5, accuracy: 0.02)
        XCTAssertEqual(path.waypoints.last?.x ?? -1, 500, accuracy: 0.001)
        XCTAssertEqual(path.waypoints.last?.y ?? -1, 200, accuracy: 0.001)

        // > 6000 pt/s when NOT dragging instant-warps; when dragging still interpolates
        let ultraFast = CursorMovementPlan.plan(
            distance: 500,
            isDragging: false,
            explicitSpeedPtPerSec: 9000,
            preset: .deliberate
        )
        XCTAssertTrue(ultraFast.isImmediate)
    }

    // MARK: 4. move + click Intermediate Capture Skipping

    @MainActor
    func testMovePlusClickSkipsIntermediateCapture() {
        let moveCmd = SkydiveAppEvent.Command(kind: .move, point: SkydiveAppEvent.Point(x: 640, y: 360))
        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)
        let holdCmd = SkydiveAppEvent.Command(kind: .hold, button: .left)
        let textCmd = SkydiveAppEvent.Command(kind: .text, text: "hello")

        // move followed by click or hold skips intermediate capture
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: clickCmd))
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: holdCmd))
        // move followed by text does NOT skip intermediate capture
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: textCmd))
        // move as final command does NOT skip capture
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: nil))
    }

    // MARK: 5. SyntheticAppFocusEnforcer Reactivation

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
