import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Computer Commands Execution Acceleration Tests

final class CommandAccelerationTests: XCTestCase {

    // MARK: 1. Legacy & Non-Canonical Tools Purged (Pure 33-Command Skydive Protocol)

    func testLegacyAndDeprecatedCopilotExtensionVerbsPurged() {
        let supportedNames = Set(DesktopSession.supportedCommandKinds.map(\.rawValue))
        XCTAssertEqual(supportedNames.count, 33)

        for purged in [
            "run_actions", "menu_action", "manage_windows", "read_text", "inspect_ui",
            "open_app", "open_url", "say", "done", "recall_screen", "zoom",
            "type_text", "draw_shape", "clear_shapes"
        ] {
            XCTAssertFalse(supportedNames.contains(purged), "Purged verb '\(purged)' must not be in canonical 33 commands")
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

    func testCursorSpeedPresetsLogarithmicCurveAndLinearDragInterpolation() {
        // .fast preset instant-warps when no explicit speed and not dragging
        let fastPlan = CursorMovementPlan.compute(
            from: CGPoint(x: 100, y: 100),
            to: CGPoint(x: 700, y: 100),
            preset: .fast,
            explicitSpeedPtsPerSec: nil,
            isDragging: false
        )
        XCTAssertTrue(fastPlan.isInstant)
        XCTAssertEqual(fastPlan.waypoints, [CGPoint(x: 700, y: 100)])

        // .balanced (1200 pt/s @ 600pt -> 0.5s) & .deliberate (650 pt/s @ 600pt -> ~0.923s) smooth-interpolate
        let balancedPlan = CursorMovementPlan.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 600, y: 0),
            preset: .balanced,
            explicitSpeedPtsPerSec: nil,
            isDragging: false
        )
        XCTAssertFalse(balancedPlan.isInstant)
        XCTAssertEqual(balancedPlan.durationSeconds, 0.5, accuracy: 0.02)
        XCTAssertGreaterThan(balancedPlan.waypoints.count, 5)
        XCTAssertEqual(balancedPlan.waypoints.last?.x ?? -1, 600, accuracy: 0.001)

        let deliberatePlan = CursorMovementPlan.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 600, y: 0),
            preset: .deliberate,
            explicitSpeedPtsPerSec: nil,
            isDragging: false
        )
        XCTAssertFalse(deliberatePlan.isInstant)
        XCTAssertGreaterThan(deliberatePlan.durationSeconds, balancedPlan.durationSeconds)
        XCTAssertEqual(deliberatePlan.durationSeconds, 600.0 / 650.0, accuracy: 0.03)

        // Explicit SPEED >= 1 pt/s uses linear distance / speed even on .fast preset
        let timedDrag = CursorMovementPlan.compute(
            from: CGPoint(x: 100, y: 200),
            to: CGPoint(x: 500, y: 200),
            preset: .fast,
            explicitSpeedPtsPerSec: 800,
            isDragging: true
        )
        XCTAssertFalse(timedDrag.isInstant)
        XCTAssertEqual(timedDrag.durationSeconds, 0.5, accuracy: 0.02)
        XCTAssertEqual(timedDrag.waypoints.last?.x ?? -1, 500, accuracy: 0.001)

        // > 6000 pt/s when NOT dragging instant-warps; when dragging still interpolates
        let ultraFast = CursorMovementPlan.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 500, y: 0),
            preset: .deliberate,
            explicitSpeedPtsPerSec: 9000,
            isDragging: false
        )
        XCTAssertTrue(ultraFast.isInstant)
    }

    // MARK: 4. move + click Intermediate Capture Skipping

    @MainActor
    func testMovePlusClickSkipsIntermediateCapture() {
        let moveCmd = SkydiveAppEvent.Command(kind: .move, point: .pixel(x: 640, y: 360))
        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)
        let textCmd = SkydiveAppEvent.Command(kind: .text, text: "hello")
        let pressReturn = SkydiveAppEvent.Command(kind: .press, keyToken: "return")

        // move followed by click skips intermediate capture
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(
            justExecuted: moveCmd,
            remainingQueue: [clickCmd, textCmd, pressReturn]
        ))
        // move followed by text does NOT skip intermediate capture
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(
            justExecuted: moveCmd,
            remainingQueue: [textCmd]
        ))
        // move as final command does NOT skip capture
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(
            justExecuted: moveCmd,
            remainingQueue: []
        ))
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
