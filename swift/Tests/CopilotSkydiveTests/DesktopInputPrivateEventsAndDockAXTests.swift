import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class DesktopInputPrivateEventsAndDockAXTests: XCTestCase {

    // MARK: - Helpers

    private struct PostedMouseEvent: Equatable, Sendable {
        let button: SkydiveAppEvent.MouseButton
        let down: Bool
        let point: CGPoint
        let clickState: Int
        let flagsRawValue: UInt64
    }

    private final class ClickEventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _dockProbes: [CGPoint] = []
        private var _dockProbeOffMain: [Bool] = []
        private var _dockPresses: Int = 0
        private var _dockPressOffMain: [Bool] = []
        private var _cursorMoves: [CGPoint] = []
        private var _cursorClicks: [CGPoint] = []
        private var _postedButtons: [PostedMouseEvent] = []

        var dockProbes: [CGPoint] { lock.withLock { _dockProbes } }
        var dockProbeOffMain: [Bool] { lock.withLock { _dockProbeOffMain } }
        var dockPresses: Int { lock.withLock { _dockPresses } }
        var dockPressOffMain: [Bool] { lock.withLock { _dockPressOffMain } }
        var cursorMoves: [CGPoint] { lock.withLock { _cursorMoves } }
        var cursorClicks: [CGPoint] { lock.withLock { _cursorClicks } }
        var postedButtons: [PostedMouseEvent] { lock.withLock { _postedButtons } }

        func recordDockProbe(at point: CGPoint) {
            lock.withLock {
                _dockProbes.append(point)
                _dockProbeOffMain.append(!Thread.isMainThread)
            }
        }

        func recordDockPress() {
            lock.withLock {
                _dockPresses += 1
                _dockPressOffMain.append(!Thread.isMainThread)
            }
        }

        func recordCursorMove(_ point: CGPoint) {
            lock.withLock { _cursorMoves.append(point) }
        }

        func recordCursorClick(_ point: CGPoint) {
            lock.withLock { _cursorClicks.append(point) }
        }

        func recordPostedButton(
            _ button: SkydiveAppEvent.MouseButton,
            down: Bool,
            at point: CGPoint,
            clickState: Int,
            flags: CGEventFlags
        ) {
            lock.withLock {
                _postedButtons.append(
                    PostedMouseEvent(
                        button: button,
                        down: down,
                        point: point,
                        clickState: clickState,
                        flagsRawValue: flags.rawValue
                    )
                )
            }
        }
    }

    private func makeIsolatedPhysicalMonitor() -> PhysicalInputMonitor {
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { _ in false },
            isKeyDown: { _ in false },
            modifierFlags: { [] },
            initialModifierFlags: { [] }
        )
        return PhysicalInputMonitor(
            quietPeriods: .init(pointerMs: 120, keyboardMs: 120, clickMs: 120),
            hardwareHoldProbe: probe
        )
    }

    private func makeExecutor(
        recorder: ClickEventRecorder,
        dockBackend: DesktopInput.DockAXBackend,
        physicalMonitor: PhysicalInputMonitor? = nil,
        onLeftClickDismissAnnotation: (@Sendable (CGPoint) -> Bool)? = nil
    ) -> CommandExecutor {
        var delegates = CommandExecutor.Delegates()
        delegates.dockAXBackend = dockBackend
        delegates.onCursorMoved = { pt in recorder.recordCursorMove(pt) }
        delegates.onCursorClicked = { pt in recorder.recordCursorClick(pt) }
        delegates.onClickMouseButtonPosted = { button, down, pt, clickState, flags in
            recorder.recordPostedButton(button, down: down, at: pt, clickState: clickState, flags: flags)
        }
        delegates.onLeftClickDismissAnnotation = onLeftClickDismissAnnotation
        return CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1512,
                frameHeight: 982,
                screenBounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
            ),
            physicalMonitor: physicalMonitor ?? makeIsolatedPhysicalMonitor(),
            periodGuard: PeriodSubstitutionGuard(readEnabled: { nil }, writeEnabled: { _ in }),
            delegates: delegates
        )
    }

    // MARK: - 1. VirtualInput Private-Source Isolation & Unconditional Flags

    func testAllVirtualInputSyntheticEventFactoriesClearEmptyFlagsPreserveExplicitFlagsAndStampSyntheticTag() throws {
        XCTAssertNotNil(
            VirtualInput.makePrivateEventSource(),
            "makePrivateEventSource() must create a .privateState CGEventSource"
        )

        let pt = CGPoint(x: 756.5, y: 950.0)
        let explicitShift: CGEventFlags = [.maskShift]
        let explicitCmd: CGEventFlags = [.maskCommand]
        let explicitCtrlOpt: CGEventFlags = [.maskControl, .maskAlternate]

        // 1. makeMoveEvent
        let plainMove = try XCTUnwrap(VirtualInput.makeMoveEvent(to: pt))
        XCTAssertEqual(plainMove.type, .mouseMoved)
        XCTAssertEqual(plainMove.flags, [], "Plain makeMoveEvent must guarantee flags == []")
        XCTAssertEqual(plainMove.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(plainMove.location.x, pt.x, accuracy: 0.5)
        XCTAssertEqual(plainMove.location.y, pt.y, accuracy: 0.5)

        let shiftMove = try XCTUnwrap(VirtualInput.makeMoveEvent(to: pt, flags: explicitShift))
        XCTAssertEqual(shiftMove.flags, explicitShift)
        XCTAssertEqual(shiftMove.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        // 2. makeDragEvent across left / right / middle
        let dragExpectations: [(SkydiveAppEvent.MouseButton, CGEventType)] = [
            (.left, .leftMouseDragged),
            (.right, .rightMouseDragged),
            (.middle, .otherMouseDragged),
        ]
        for (button, expectedType) in dragExpectations {
            let plainDrag = try XCTUnwrap(VirtualInput.makeDragEvent(to: pt, button: button))
            XCTAssertEqual(plainDrag.type, expectedType)
            XCTAssertEqual(plainDrag.flags, [], "Plain makeDragEvent(\(button)) must guarantee flags == []")
            XCTAssertEqual(plainDrag.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

            let cmdDrag = try XCTUnwrap(VirtualInput.makeDragEvent(to: pt, button: button, flags: explicitCmd))
            XCTAssertEqual(cmdDrag.flags, explicitCmd)
            XCTAssertEqual(cmdDrag.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        }

        // 3. makeMouseButtonEvent across left / right / middle and down / up + clickState
        let buttonExpectations: [(SkydiveAppEvent.MouseButton, Bool, CGEventType, Int)] = [
            (.left, true, .leftMouseDown, 1),
            (.left, false, .leftMouseUp, 1),
            (.right, true, .rightMouseDown, 1),
            (.right, false, .rightMouseUp, 1),
            (.middle, true, .otherMouseDown, 2),
            (.middle, false, .otherMouseUp, 2),
        ]
        for (button, down, expectedType, clickState) in buttonExpectations {
            let plainClick = try XCTUnwrap(
                VirtualInput.makeMouseButtonEvent(button, down: down, at: pt, clickState: clickState)
            )
            XCTAssertEqual(plainClick.type, expectedType)
            XCTAssertEqual(plainClick.flags, [], "Plain makeMouseButtonEvent(\(button), down:\(down)) must guarantee flags == []")
            XCTAssertEqual(plainClick.getIntegerValueField(.mouseEventClickState), Int64(clickState))
            XCTAssertEqual(plainClick.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

            let modClick = try XCTUnwrap(
                VirtualInput.makeMouseButtonEvent(button, down: down, at: pt, clickState: clickState, flags: explicitShift)
            )
            XCTAssertEqual(modClick.flags, explicitShift)
            XCTAssertEqual(modClick.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        }

        // 4. makeScrollEvent
        let plainScroll = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: -120, dx: 30))
        XCTAssertEqual(plainScroll.flags, [], "Plain makeScrollEvent must guarantee flags == []")
        XCTAssertEqual(plainScroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 120)
        XCTAssertEqual(plainScroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -30)
        XCTAssertEqual(plainScroll.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        let shiftScroll = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: 60, dx: 0, flags: explicitShift))
        XCTAssertEqual(shiftScroll.flags, explicitShift)
        XCTAssertEqual(shiftScroll.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        // 5. makeKeyEvent
        let plainKeyDown = try XCTUnwrap(VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_ANSI_A), down: true))
        XCTAssertEqual(plainKeyDown.flags, [], "Plain makeKeyEvent must guarantee flags == []")
        XCTAssertEqual(plainKeyDown.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        let modKeyDown = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_Space), down: true, flags: explicitCtrlOpt)
        )
        XCTAssertEqual(modKeyDown.flags, explicitCtrlOpt)
        XCTAssertEqual(modKeyDown.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        // 6. makeUnicodeChunkEvents
        let unicodeUnits = Array("Skydive 中文".utf16)
        let unicodePair = try XCTUnwrap(VirtualInput.makeUnicodeChunkEvents(unicodeUnits))
        XCTAssertEqual(unicodePair.down.flags, [], "makeUnicodeChunkEvents down must guarantee flags == []")
        XCTAssertEqual(unicodePair.up.flags, [], "makeUnicodeChunkEvents up must guarantee flags == []")
        XCTAssertEqual(unicodePair.down.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(unicodePair.up.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
    }

    func testAllVirtualInputSyntheticEventFactoriesFailClosedWhenPrivateEventSourceIsNil() {
        let pt = CGPoint(x: 756.5, y: 950.0)
        let nilSource: () -> CGEventSource? = { nil }

        XCTAssertNil(VirtualInput.makeMoveEvent(to: pt, eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeMoveEvent(to: pt, flags: [.maskShift], eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeDragEvent(to: pt, button: .left, eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeDragEvent(to: pt, button: .right, flags: [.maskCommand], eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeMouseButtonEvent(.left, down: true, at: pt, eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeMouseButtonEvent(.right, down: false, at: pt, flags: [.maskControl], eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeScrollEvent(dy: -120, dx: 20, eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_ANSI_A), down: true, eventSourceProvider: nilSource))
        XCTAssertNil(VirtualInput.makeUnicodeChunkEvents(Array("hello".utf16), eventSourceProvider: nilSource))

        // Partial failure on the second source call in makeUnicodeChunkEvents must also fail closed.
        var callCount = 0
        let secondNilSource: () -> CGEventSource? = {
            callCount += 1
            return callCount == 1 ? VirtualInput.makePrivateEventSource() : nil
        }
        XCTAssertNil(VirtualInput.makeUnicodeChunkEvents(Array("hello".utf16), eventSourceProvider: secondNilSource))
    }

    // MARK: - 2. Dock AXApplicationDockItem Candidate Verification

    func testResolveApplicationDockItemCandidateVerifiesHitParentOwnerSubroleAndFrame() {
        let point = CGPoint(x: 756, y: 950)
        let dockFrame = CGRect(x: 726, y: 920, width: 60, height: 60)
        let appItem = MockUIElement(
            role: kAXDockItemRole,
            subrole: kAXApplicationDockItemSubrole,
            frame: dockFrame
        )
        let badgeChild = MockUIElement(
            role: "AXStaticText",
            subrole: nil,
            frame: CGRect(x: 750, y: 944, width: 14, height: 14)
        )

        // Direct hit on AXApplicationDockItem owned by com.apple.dock containing point.
        XCTAssertTrue(VirtualInput.shouldProbeLiveDockAX(topmostOwnerBundleID: "com.apple.dock"))
        XCTAssertTrue(VirtualInput.shouldProbeLiveDockAX(topmostOwnerBundleID: nil))
        XCTAssertFalse(VirtualInput.shouldProbeLiveDockAX(topmostOwnerBundleID: "com.google.Chrome"))
        XCTAssertFalse(VirtualInput.shouldProbeLiveDockAX(topmostOwnerBundleID: "com.microsoft.teams2"))
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: appItem,
                parent: nil,
                ownerBundleID: "com.apple.dock",
                at: point
            ),
            .hit
        )

        // Child sub-element whose immediate parent is verified AXApplicationDockItem.
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: badgeChild,
                parent: appItem,
                ownerBundleID: "com.apple.dock",
                at: point
            ),
            .parent
        )

        // Non-application Dock subroles must NEVER match.
        for nonAppSubrole in [
            "AXTrashDockItem",
            "AXFolderDockItem",
            "AXSeparatorDockItem",
            "AXSpacerDockItem",
            "AXMinimizedWindowDockItem",
            "AXDocumentDockItem",
        ] {
            let other = MockUIElement(role: kAXDockItemRole, subrole: nonAppSubrole, frame: dockFrame)
            XCTAssertEqual(
                VirtualInput.resolveApplicationDockItemCandidate(
                    hit: other,
                    parent: nil,
                    ownerBundleID: "com.apple.dock",
                    at: point
                ),
                .none,
                "Subrole \(nonAppSubrole) must not be treated as AXApplicationDockItem"
            )
        }

        // Wrong owner bundle ID, zero frame, or off-point frame must NEVER match.
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: appItem,
                parent: nil,
                ownerBundleID: "com.google.Chrome",
                at: point
            ),
            .none
        )
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: appItem,
                parent: nil,
                ownerBundleID: nil,
                at: point
            ),
            .none
        )
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: MockUIElement(role: kAXDockItemRole, subrole: kAXApplicationDockItemSubrole, frame: .zero),
                parent: nil,
                ownerBundleID: "com.apple.dock",
                at: point
            ),
            .none
        )
        XCTAssertEqual(
            VirtualInput.resolveApplicationDockItemCandidate(
                hit: MockUIElement(
                    role: kAXDockItemRole,
                    subrole: kAXApplicationDockItemSubrole,
                    frame: dockFrame.offsetBy(dx: 100, dy: 0)
                ),
                parent: nil,
                ownerBundleID: "com.apple.dock",
                at: point
            ),
            .none
        )
    }

    // MARK: - 3. CommandExecutor.executeClick Dock AXPress Fast-Path & Guards

    func testPlainLeftClickOnApplicationDockItemUsesAXPressWithoutPostingRawMouseEvents() async throws {
        let recorder = ClickEventRecorder()
        let backend = DesktopInput.DockAXBackend { pt in
            recorder.recordDockProbe(at: pt)
            return {
                recorder.recordDockPress()
                return .pressed
            }
        }
        let executor = makeExecutor(recorder: recorder, dockBackend: backend)
        let cmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )

        let completed = try await executor.execute(cmd)

        XCTAssertEqual(completed.telemetryNote, "dock_ax_press")
        XCTAssertEqual(completed.screenPoint, CGPoint(x: 756, y: 950))
        XCTAssertEqual(recorder.dockProbes, [CGPoint(x: 756, y: 950)])
        XCTAssertEqual(recorder.dockProbeOffMain, [true], "Dock AX probe must run off the main thread")
        XCTAssertEqual(recorder.dockPresses, 1)
        XCTAssertEqual(recorder.dockPressOffMain, [true], "Dock AXPress must run off the main thread")
        XCTAssertTrue(
            recorder.postedButtons.isEmpty,
            "Verified AXApplicationDockItem press must bypass raw mouse CGEvents completely"
        )
        XCTAssertEqual(recorder.cursorMoves, [CGPoint(x: 756, y: 950)])
        XCTAssertEqual(recorder.cursorClicks, [CGPoint(x: 756, y: 950)])
        XCTAssertEqual(executor.state.cursorPosition, CGPoint(x: 756, y: 950))
    }

    func testRightClickDoubleClickModifiedClickAndDismissedClickNeverInterceptWithDockAXPress() async throws {
        let recorder = ClickEventRecorder()
        let backend = DesktopInput.DockAXBackend { pt in
            recorder.recordDockProbe(at: pt)
            return {
                recorder.recordDockPress()
                return .pressed
            }
        }
        let executor = makeExecutor(recorder: recorder, dockBackend: backend)
        let pt = SkydiveAppEvent.Point(x: 756, y: 950)

        // 1. Intentional right-click on Dock icon -> must NOT intercept.
        let rightResult = try await executor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .right, clickCount: 1)
        )
        XCTAssertNil(rightResult.telemetryNote)
        XCTAssertEqual(recorder.dockProbes.count, 0)
        XCTAssertEqual(recorder.dockPresses, 0)
        XCTAssertEqual(recorder.postedButtons.map(\.button), [.right, .right])

        // 2. Middle-click on Dock icon -> must NOT intercept.
        let middleResult = try await executor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .middle, clickCount: 1)
        )
        XCTAssertNil(middleResult.telemetryNote)
        XCTAssertEqual(recorder.dockProbes.count, 0)
        XCTAssertEqual(recorder.postedButtons.suffix(2).map(\.button), [.middle, .middle])

        // 3. Explicit double left-click -> must NOT intercept.
        let doubleResult = try await executor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .left, clickCount: 2)
        )
        XCTAssertNil(doubleResult.telemetryNote)
        XCTAssertEqual(recorder.dockProbes.count, 0)
        XCTAssertEqual(recorder.postedButtons.suffix(4).map(\.clickState), [1, 1, 2, 2])

        // 4. Modified left-click (`hold ctrl` + `click`) -> must NOT intercept and preserves `.maskControl`.
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, keyToken: "ctrl"))
        let modifiedResult = try await executor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .left, clickCount: 1)
        )
        _ = executor.releaseAllHeldInputs()
        XCTAssertNil(modifiedResult.telemetryNote)
        XCTAssertEqual(recorder.dockProbes.count, 0)
        XCTAssertEqual(recorder.postedButtons.suffix(2).map(\.flagsRawValue), [
            CGEventFlags.maskControl.rawValue,
            CGEventFlags.maskControl.rawValue,
        ])

        // 5. Annotation-dismissing left click -> must NOT intercept with Dock AXPress.
        let dismissRecorder = ClickEventRecorder()
        let dismissExecutor = makeExecutor(
            recorder: dismissRecorder,
            dockBackend: DesktopInput.DockAXBackend { pt in
                dismissRecorder.recordDockProbe(at: pt)
                return {
                    dismissRecorder.recordDockPress()
                    return .pressed
                }
            },
            onLeftClickDismissAnnotation: { _ in true }
        )
        let dismissResult = try await dismissExecutor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .left, clickCount: 1)
        )
        XCTAssertTrue(dismissResult.dismissedAnnotation)
        XCTAssertNil(dismissResult.telemetryNote)
        XCTAssertEqual(dismissRecorder.dockProbes.count, 0)
        XCTAssertEqual(dismissRecorder.dockPresses, 0)
        XCTAssertEqual(dismissRecorder.postedButtons.count, 2)

        // 6. Rapid second single left-click at the same point (`resolvedClickState == 2`) -> must NOT intercept.
        let consecutiveRecorder = ClickEventRecorder()
        let consecutiveExecutor = makeExecutor(
            recorder: consecutiveRecorder,
            dockBackend: DesktopInput.DockAXBackend { p in
                consecutiveRecorder.recordDockProbe(at: p)
                return {
                    consecutiveRecorder.recordDockPress()
                    return .pressed
                }
            }
        )
        let first = try await consecutiveExecutor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .left, clickCount: 1)
        )
        let second = try await consecutiveExecutor.execute(
            SkydiveAppEvent.Command(kind: .click, point: pt, button: .left, clickCount: 1)
        )
        XCTAssertEqual(first.telemetryNote, "dock_ax_press")
        XCTAssertNil(second.telemetryNote)
        XCTAssertEqual(consecutiveRecorder.dockProbes.count, 1)
        XCTAssertEqual(consecutiveRecorder.dockPresses, 1)
        XCTAssertEqual(consecutiveRecorder.postedButtons.map(\.clickState), [2, 2])
    }

    func testFailedDockAXPressAndNonDockTargetFallBackCleanlyToCGEventClickWithoutDuplicateVisualRipple() async throws {
        // Case A: AXPress definitively did not execute (`.notEligibleOrNoPress`) -> seamless fallback
        // with single cursor move/click callback.
        let failRecorder = ClickEventRecorder()
        let failBackend = DesktopInput.DockAXBackend { pt in
            failRecorder.recordDockProbe(at: pt)
            return {
                failRecorder.recordDockPress()
                return .notEligibleOrNoPress
            }
        }
        let failExecutor = makeExecutor(recorder: failRecorder, dockBackend: failBackend)
        let cmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )
        let failCompleted = try await failExecutor.execute(cmd)

        XCTAssertNil(failCompleted.telemetryNote)
        XCTAssertEqual(failRecorder.dockProbes.count, 1)
        XCTAssertEqual(failRecorder.dockPresses, 1)
        XCTAssertEqual(failRecorder.postedButtons.count, 2)
        XCTAssertEqual(failRecorder.postedButtons.map(\.down), [true, false])
        XCTAssertEqual(failRecorder.postedButtons.map(\.flagsRawValue), [0, 0])
        XCTAssertEqual(failRecorder.cursorMoves.count, 1, "Fallback must not emit duplicate onCursorMoved")
        XCTAssertEqual(failRecorder.cursorClicks.count, 1, "Fallback must not emit duplicate onCursorClicked")

        // Case B: AX probe returns nil (non-Dock element / pre-probe timeout) -> standard CGEvent click path.
        let missRecorder = ClickEventRecorder()
        let missBackend = DesktopInput.DockAXBackend { pt in
            missRecorder.recordDockProbe(at: pt)
            return nil
        }
        let missExecutor = makeExecutor(recorder: missRecorder, dockBackend: missBackend)
        let missCompleted = try await missExecutor.execute(cmd)

        XCTAssertNil(missCompleted.telemetryNote)
        XCTAssertEqual(missRecorder.dockProbes.count, 1)
        XCTAssertEqual(missRecorder.dockPresses, 0)
        XCTAssertEqual(missRecorder.postedButtons.count, 2)
        XCTAssertEqual(missRecorder.cursorMoves.count, 1)
        XCTAssertEqual(missRecorder.cursorClicks.count, 1)
    }

    func testDockAXPressTimeoutSurfacesUncertainWithoutDoubleFiringRawCGEventClick() async throws {
        // Verify AXError classification distinguishes timeout (.cannotComplete) from non-press errors.
        XCTAssertEqual(VirtualInput.classifyDockAXPressError(.success), .pressed)
        XCTAssertEqual(VirtualInput.classifyDockAXPressError(.cannotComplete), .pressTimedOut)
        XCTAssertEqual(VirtualInput.classifyDockAXPressError(.actionUnsupported), .notEligibleOrNoPress)
        XCTAssertEqual(VirtualInput.classifyDockAXPressError(.invalidUIElement), .notEligibleOrNoPress)
        XCTAssertEqual(VirtualInput.classifyDockAXPressError(.apiDisabled), .notEligibleOrNoPress)
        XCTAssertEqual(VirtualInput.liveDockAXTimeoutSeconds, 0.05, accuracy: 0.0001)
        XCTAssertEqual(VirtualInput.liveDockAXPressTimeoutSeconds, 0.40, accuracy: 0.0001)

        let timeoutRecorder = ClickEventRecorder()
        let timeoutBackend = DesktopInput.DockAXBackend { pt in
            timeoutRecorder.recordDockProbe(at: pt)
            return {
                timeoutRecorder.recordDockPress()
                return .pressTimedOut
            }
        }
        let executor = makeExecutor(recorder: timeoutRecorder, dockBackend: timeoutBackend)
        let cmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )

        let completed = try await executor.execute(cmd)

        XCTAssertEqual(completed.telemetryNote, "dock_ax_press_timed_out")
        XCTAssertTrue(completed.summary.localizedCaseInsensitiveContains("timed out"))
        XCTAssertEqual(timeoutRecorder.dockProbes.count, 1)
        XCTAssertEqual(timeoutRecorder.dockPresses, 1)
        XCTAssertTrue(
            timeoutRecorder.postedButtons.isEmpty,
            ".pressTimedOut must NEVER fall back to a duplicate raw CGEvent click"
        )
        XCTAssertEqual(timeoutRecorder.cursorMoves, [CGPoint(x: 756, y: 950)])
        XCTAssertEqual(timeoutRecorder.cursorClicks, [CGPoint(x: 756, y: 950)])
    }

    func testDockAXPressDoesNotHoldExecutionPermitLockDuringSyncAXIPC() async throws {
        let enteredPress = DispatchSemaphore(value: 0)
        let allowPressFinish = DispatchSemaphore(value: 0)
        let recorder = ClickEventRecorder()
        let backend = DesktopInput.DockAXBackend { pt in
            recorder.recordDockProbe(at: pt)
            return {
                recorder.recordDockPress()
                enteredPress.signal()
                _ = allowPressFinish.wait(timeout: .now() + 2.0)
                return .pressed
            }
        }
        let executor = makeExecutor(recorder: recorder, dockBackend: backend)
        let permit = ExecutionPermit()
        let cmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )

        let clickTask = Task {
            try await ExecutionPermit.$current.withValue(permit) {
                try await executor.execute(cmd)
            }
        }

        // Wait until performDockPress() is actively blocked simulating synchronous AX IPC.
        let entered: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: enteredPress.wait(timeout: .now() + 2.0) == .success)
            }
        }
        XCTAssertTrue(entered, "Expected executeClick to enter performDockPress")

        // If ExecutionPermit's lock were held across AX IPC, permit.revoke() would block here
        // until allowPressFinish timed out!
        let revokedImmediately: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let start = CFAbsoluteTimeGetCurrent()
                permit.revoke()
                cont.resume(returning: (CFAbsoluteTimeGetCurrent() - start) < 0.25)
            }
        }
        XCTAssertTrue(revokedImmediately, "permit.revoke() must remain 0ms non-blocking while Dock AXPress IPC is in flight")
        XCTAssertTrue(permit.isRevoked)

        allowPressFinish.signal()
        let completed = try await clickTask.value
        XCTAssertEqual(completed.telemetryNote, "dock_ax_press")
        XCTAssertTrue(recorder.postedButtons.isEmpty)
    }

    func testDockAXPressStrictlyRespectsExecutionPermitAndPhysicalInputMonitorGuards() async {
        let cmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )

        // 1. Held ExecutionPermit (commit barrier) blocks BEFORE probing Dock AX.
        let heldRecorder = ClickEventRecorder()
        let heldExecutor = makeExecutor(
            recorder: heldRecorder,
            dockBackend: DesktopInput.DockAXBackend { pt in
                heldRecorder.recordDockProbe(at: pt)
                return {
                    heldRecorder.recordDockPress()
                    return .pressed
                }
            }
        )
        let heldPermit = ExecutionPermit()
        heldPermit.hold()
        do {
            _ = try await ExecutionPermit.$current.withValue(heldPermit) {
                try await heldExecutor.execute(cmd)
            }
            XCTFail("Expected .withheldBeforeDispatch when ExecutionPermit is held")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .withheldBeforeDispatch)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(heldRecorder.dockProbes.count, 0)
        XCTAssertEqual(heldRecorder.dockPresses, 0)
        XCTAssertTrue(heldRecorder.cursorClicks.isEmpty)
        XCTAssertTrue(heldRecorder.postedButtons.isEmpty)

        // 2. ExecutionPermit revoked DURING Dock AX probe blocks AXPress AND prevents CGEvent fallback.
        let midRevokePermit = ExecutionPermit()
        let midRevokeRecorder = ClickEventRecorder()
        let midRevokeExecutor = makeExecutor(
            recorder: midRevokeRecorder,
            dockBackend: DesktopInput.DockAXBackend { pt in
                midRevokeRecorder.recordDockProbe(at: pt)
                midRevokePermit.revoke()
                return {
                    midRevokeRecorder.recordDockPress()
                    return .pressed
                }
            }
        )
        do {
            _ = try await ExecutionPermit.$current.withValue(midRevokePermit) {
                try await midRevokeExecutor.execute(cmd)
            }
            XCTFail("Expected .userInputConflict when ExecutionPermit is revoked mid-probe")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {
                // expected
            } else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(midRevokeRecorder.dockProbes.count, 1)
        XCTAssertEqual(midRevokeRecorder.dockPresses, 0, "Revoked permit must prevent AXPress")
        XCTAssertTrue(midRevokeRecorder.cursorClicks.isEmpty)
        XCTAssertTrue(midRevokeRecorder.postedButtons.isEmpty, "Revoked permit must NOT fall back to CGEvent")

        // 3. PhysicalInputMonitor conflict arriving DURING Dock AX probe blocks AXPress AND prevents CGEvent fallback.
        let monitor = makeIsolatedPhysicalMonitor()
        let physRecorder = ClickEventRecorder()
        let physExecutor = makeExecutor(
            recorder: physRecorder,
            dockBackend: DesktopInput.DockAXBackend { pt in
                physRecorder.recordDockProbe(at: pt)
                monitor.recordObservedMouseEvent(at: CGPoint(x: 100, y: 100), isMouseButtonDown: true)
                return {
                    physRecorder.recordDockPress()
                    return .pressed
                }
            },
            physicalMonitor: monitor
        )
        do {
            _ = try await physExecutor.execute(cmd)
            XCTFail("Expected .userInputConflict when physical click occurs during Dock AX probe")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {
                // expected
            } else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(physRecorder.dockProbes.count, 1)
        XCTAssertEqual(physRecorder.dockPresses, 0, "Physical conflict must prevent AXPress")
        XCTAssertTrue(physRecorder.cursorClicks.isEmpty)
        XCTAssertTrue(physRecorder.postedButtons.isEmpty, "Physical conflict must NOT fall back to CGEvent")
    }

    // MARK: - 4. Atomic `(down, up)` Key-Event Pre-Allocation (`VirtualInput.postKeyTap`) & `postedEvents` Accounting

    func testAtomicPostKeyTapPreallocatesBothEventsAndPostsZeroWhenUpAllocationFails() throws {
        // Case 1: Second event source call (upEvent) fails -> throws `.cannotCreateKeyboardEvent`
        // with ZERO posted events (`down` is never posted).
        var sourceCallCount = 0
        var postedEvents: [CGEvent] = []
        var sleptUs: [UInt32] = []
        XCTAssertThrowsError(
            try VirtualInput.postKeyTap(
                keyCode: CGKeyCode(kVK_Return),
                flags: [.maskCommand],
                holdUs: 12_000,
                postEvents: true,
                eventSourceProvider: {
                    sourceCallCount += 1
                    return sourceCallCount == 1 ? VirtualInput.makePrivateEventSource() : nil
                },
                postEvent: { postedEvents.append($0) },
                sleepUs: { sleptUs.append($0) }
            )
        ) { error in
            XCTAssertEqual(error as? DesktopControlError, .cannotCreateKeyboardEvent)
        }
        XCTAssertEqual(sourceCallCount, 2, "Pre-allocation must attempt both down and up sources")
        XCTAssertTrue(postedEvents.isEmpty, "Failed upEvent allocation must post ZERO events (never leak down)")
        XCTAssertTrue(sleptUs.isEmpty, "Failed pre-allocation must never sleep")

        // Case 2: Explicit eventFactory fails specifically on `down == false` -> ZERO events posted.
        var factoryPosted: [CGEvent] = []
        XCTAssertThrowsError(
            try VirtualInput.postKeyTap(
                keyCode: CGKeyCode(kVK_ANSI_A),
                flags: [],
                holdUs: 8_000,
                postEvents: true,
                eventSourceProvider: VirtualInput.makePrivateEventSource,
                eventFactory: { keyCode, down, flags, isModifier, provider in
                    guard down else { return nil }
                    return VirtualInput.makeKeyEvent(
                        keyCode: keyCode,
                        down: true,
                        flags: flags,
                        isModifierFlagsChanged: isModifier,
                        eventSourceProvider: provider
                    )
                },
                postEvent: { factoryPosted.append($0) },
                sleepUs: { _ in XCTFail("Must not sleep when upEvent allocation fails") }
            )
        ) { error in
            XCTAssertEqual(error as? DesktopControlError, .cannotCreateKeyboardEvent)
        }
        XCTAssertTrue(factoryPosted.isEmpty, "downEvent must never be posted when upEvent allocation returns nil")

        // Case 3: Both down and up succeed -> posts down, sleeps holdUs, posts up, returns 2.
        var okEvents: [CGEvent] = []
        var okSleeps: [UInt32] = []
        let count = try VirtualInput.postKeyTap(
            keyCode: CGKeyCode(kVK_Shift),
            flags: [.maskShift, .maskCommand],
            upFlags: [.maskCommand],
            isModifierFlagsChanged: true,
            holdUs: 10_000,
            postEvents: true,
            eventSourceProvider: VirtualInput.makePrivateEventSource,
            postEvent: { okEvents.append($0) },
            sleepUs: { okSleeps.append($0) }
        )
        XCTAssertEqual(count, 2)
        XCTAssertEqual(okEvents.count, 2)
        XCTAssertEqual(okSleeps, [10_000])
        XCTAssertEqual(okEvents[0].type, .flagsChanged)
        XCTAssertEqual(okEvents[1].type, .flagsChanged)
        XCTAssertEqual(okEvents[0].flags, [.maskShift, .maskCommand])
        XCTAssertEqual(okEvents[1].flags, [.maskCommand])
        XCTAssertEqual(okEvents[0].getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(okEvents[1].getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)

        // Case 4: Held ExecutionPermit withholds commit key before posting down -> 0 posted events.
        let heldPermit = ExecutionPermit()
        heldPermit.hold()
        var withheldEvents: [CGEvent] = []
        XCTAssertThrowsError(
            try ExecutionPermit.$current.withValue(heldPermit) {
                try VirtualInput.postKeyTap(
                    keyCode: CGKeyCode(kVK_Return),
                    flags: [],
                    holdUs: 5_000,
                    postEvents: true,
                    eventSourceProvider: VirtualInput.makePrivateEventSource,
                    postEvent: { withheldEvents.append($0) },
                    sleepUs: { _ in XCTFail("Must not sleep when permit withholds keyDown") }
                )
            }
        ) { error in
            XCTAssertEqual(error as? DesktopControlError, .withheldBeforeDispatch)
        }
        XCTAssertTrue(withheldEvents.isEmpty)
    }

    func testDockAXPressTimeoutVerifiesNSWorkspaceActivationAndLaunchState() async throws {
        let finder = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.finder",
            bundleURL: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
            localizedName: "Finder",
            pid: 100
        )
        let safari = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.Safari",
            bundleURL: URL(fileURLWithPath: "/Applications/Safari.app"),
            localizedName: "Safari",
            pid: 200
        )
        let notes = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.Notes",
            bundleURL: URL(fileURLWithPath: "/System/Applications/Notes.app"),
            localizedName: "Notes",
            pid: 300
        )

        // 1. Target was running in background, AXPress returned `.cannotComplete`, and target
        //    became frontmost -> classified cleanly as `.pressed` (`succeeded`).
        let activatedOutcome = VirtualInput.classifyDockAXPressResult(
            .cannotComplete,
            targetApp: safari,
            prePressSnapshot: .init(frontmost: finder, running: [finder, safari]),
            postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
        )
        XCTAssertEqual(activatedOutcome, .pressed)

        // 2. Target was NOT running, AXPress returned `.cannotComplete`, and target newly appeared
        //    in `runningApplications` while launching -> classified cleanly as `.pressed`.
        let launchedOutcome = VirtualInput.classifyDockAXPressResult(
            .cannotComplete,
            targetApp: notes,
            prePressSnapshot: .init(frontmost: finder, running: [finder]),
            postPressSnapshotProvider: { .init(frontmost: finder, running: [finder, notes]) }
        )
        XCTAssertEqual(launchedOutcome, .pressed)

        // 3. Negative control: Target was ALREADY running in background, AXPress timed out, and
        //    target stayed in background (did NOT activate, no new PID) -> stays `.pressTimedOut`.
        let backgroundUnchanged = VirtualInput.classifyDockAXPressResult(
            .cannotComplete,
            targetApp: safari,
            prePressSnapshot: .init(frontmost: finder, running: [finder, safari]),
            postPressSnapshotProvider: { .init(frontmost: finder, running: [finder, safari]) }
        )
        XCTAssertEqual(backgroundUnchanged, .pressTimedOut)

        // 4. Negative control: Target was NOT running and STILL not running -> `.pressTimedOut`.
        let notLaunched = VirtualInput.classifyDockAXPressResult(
            .cannotComplete,
            targetApp: notes,
            prePressSnapshot: .init(frontmost: finder, running: [finder]),
            postPressSnapshotProvider: { .init(frontmost: finder, running: [finder]) }
        )
        XCTAssertEqual(notLaunched, .pressTimedOut)

        // 5. Negative control: Target was ALREADY frontmost before press, empty target, or unrelated
        //    app activated -> fail closed as `.pressTimedOut`.
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: safari,
                prePressSnapshot: .init(frontmost: safari, running: [finder, safari]),
                postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
            ),
            .pressTimedOut
        )
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: notes,
                prePressSnapshot: .init(frontmost: finder, running: [finder]),
                postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
            ),
            .pressTimedOut
        )
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: DesktopInput.DockAppIdentity(),
                prePressSnapshot: .init(frontmost: finder, running: [finder]),
                postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
            ),
            .pressTimedOut
        )

        // 6. Bundle ID takes precedence over spoofed localizedName when both bundle IDs are present.
        let spoofedSafari = DesktopInput.DockAppIdentity(
            bundleID: "com.evil.FakeSafari",
            localizedName: "Safari",
            pid: 999
        )
        XCTAssertFalse(safari.matches(spoofedSafari))

        // 7. End-to-end CommandExecutor verification via `DockAXBackend.verified`:
        //    (a) Timeout with verified activation resolves to `dock_ax_press` + `postedEvents == 1` + 0 raw buttons.
        let activatedSnapshotIndex = SharedLockedBox(0)
        let activatedRecorder = ClickEventRecorder()
        let activatedBackend = DesktopInput.DockAXBackend.verified(
            resolveTargetAndPress: { pt in
                activatedRecorder.recordDockProbe(at: pt)
                return (
                    target: DesktopInput.DockAppIdentity(bundleID: "com.apple.Safari", localizedName: "Safari"),
                    press: {
                        activatedRecorder.recordDockPress()
                        return .cannotComplete
                    }
                )
            },
            workspaceSnapshotProvider: {
                var idx = 0
                activatedSnapshotIndex.mutate { val in
                    idx = val
                    val += 1
                }
                return idx == 0
                    ? .init(frontmost: finder, running: [finder, safari])
                    : .init(frontmost: safari, running: [finder, safari])
            }
        )
        let activatedExecutor = makeExecutor(recorder: activatedRecorder, dockBackend: activatedBackend)
        let clickCmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )
        let activatedCompleted = try await activatedExecutor.execute(clickCmd)
        XCTAssertEqual(activatedCompleted.telemetryNote, "dock_ax_press")
        XCTAssertEqual(activatedCompleted.postedEvents, 1)
        XCTAssertEqual(activatedExecutor.postedEvents, 1)
        XCTAssertTrue(activatedRecorder.postedButtons.isEmpty)

        //    (b) Timeout WITHOUT activation/launch stays `dock_ax_press_timed_out` + `postedEvents == 1`
        //        and STILL never double-fires a raw CGEvent click.
        let timedOutRecorder = ClickEventRecorder()
        let timedOutBackend = DesktopInput.DockAXBackend.verified(
            resolveTargetAndPress: { pt in
                timedOutRecorder.recordDockProbe(at: pt)
                return (
                    target: DesktopInput.DockAppIdentity(bundleID: "com.apple.Notes", localizedName: "Notes"),
                    press: {
                        timedOutRecorder.recordDockPress()
                        return .cannotComplete
                    }
                )
            },
            workspaceSnapshotProvider: {
                .init(frontmost: finder, running: [finder])
            }
        )
        let timedOutExecutor = makeExecutor(recorder: timedOutRecorder, dockBackend: timedOutBackend)
        let timedOutCompleted = try await timedOutExecutor.execute(clickCmd)
        XCTAssertEqual(timedOutCompleted.telemetryNote, "dock_ax_press_timed_out")
        XCTAssertEqual(timedOutCompleted.postedEvents, 1)
        XCTAssertEqual(timedOutExecutor.postedEvents, 1)
        XCTAssertTrue(timedOutRecorder.postedButtons.isEmpty)
    }

    func testCommandExecutorReportsDeliveredUTF16UnitsAndPostedEventsDelta() async throws {
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            periodGuard: PeriodSubstitutionGuard(readEnabled: { nil }, writeEnabled: { _ in })
        )
        let baseline = executor.postedEvents
        XCTAssertEqual(baseline, 0)

        // Surrogate-pair emoji (2 UTF-16 units) + CJK (1) + ASCII (2) + newline Return (1) = 6 UTF-16 units.
        let textPayload = "hi圣😀\n"
        let textCompleted = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: textPayload))
        XCTAssertEqual(textCompleted.deliveredUTF16Units, textPayload.utf16.count)
        XCTAssertEqual(textCompleted.deliveredUTF16Units, 6)
        XCTAssertEqual(textCompleted.postedEvents, 0, "Dry-run (postEvents == false) posts 0 real CGEvents")
        XCTAssertEqual(executor.postedEventsDelta(since: baseline), 0)
    }

    func testDockAXPressAbortsWhenPermitRevokedOrHeldDuringPrePressWorkspaceSnapshotCapture() async {
        let finder = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.finder",
            localizedName: "Finder",
            pid: 100
        )
        let safari = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.Safari",
            localizedName: "Safari",
            pid: 200
        )
        let clickCmd = SkydiveAppEvent.Command(
            kind: .click,
            point: SkydiveAppEvent.Point(x: 756, y: 950),
            button: .left,
            clickCount: 1
        )

        // 1. Voice brake (`permit.revoke()`) arriving while capturing pre-press NSWorkspace snapshot
        //    must abort BEFORE `AXPress` executes and must NOT fall back to raw CGEvent click.
        let revokePermit = ExecutionPermit()
        let revokeRecorder = ClickEventRecorder()
        let revokeBackend = DesktopInput.DockAXBackend.verified(
            resolveTargetAndPress: { pt in
                revokeRecorder.recordDockProbe(at: pt)
                return (
                    target: safari,
                    press: {
                        revokeRecorder.recordDockPress()
                        return .success
                    }
                )
            },
            workspaceSnapshotProvider: {
                revokePermit.revoke()
                return .init(frontmost: finder, running: [finder, safari])
            }
        )
        let revokeExecutor = makeExecutor(recorder: revokeRecorder, dockBackend: revokeBackend)
        do {
            _ = try await ExecutionPermit.$current.withValue(revokePermit) {
                try await revokeExecutor.execute(clickCmd)
            }
            XCTFail("Expected .userInputConflict when permit is revoked during pre-press workspace snapshot")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {
                // expected
            } else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(revokeRecorder.dockProbes.count, 1)
        XCTAssertEqual(revokeRecorder.dockPresses, 0, "Revoked permit during pre-press snapshot must prevent AXPress")
        XCTAssertTrue(revokeRecorder.postedButtons.isEmpty)
        XCTAssertEqual(revokeExecutor.postedEvents, 0)

        // 2. Late voice hold (`permit.hold()`) arriving during pre-press snapshot must withhold before AXPress.
        let holdPermit = ExecutionPermit()
        let holdRecorder = ClickEventRecorder()
        let holdBackend = DesktopInput.DockAXBackend.verified(
            resolveTargetAndPress: { pt in
                holdRecorder.recordDockProbe(at: pt)
                return (
                    target: safari,
                    press: {
                        holdRecorder.recordDockPress()
                        return .success
                    }
                )
            },
            workspaceSnapshotProvider: {
                holdPermit.hold()
                return .init(frontmost: finder, running: [finder, safari])
            }
        )
        let holdExecutor = makeExecutor(recorder: holdRecorder, dockBackend: holdBackend)
        do {
            _ = try await ExecutionPermit.$current.withValue(holdPermit) {
                try await holdExecutor.execute(clickCmd)
            }
            XCTFail("Expected .withheldBeforeDispatch when permit is held during pre-press workspace snapshot")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .withheldBeforeDispatch)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(holdRecorder.dockProbes.count, 1)
        XCTAssertEqual(holdRecorder.dockPresses, 0, "Held permit during pre-press snapshot must withhold AXPress")
        XCTAssertTrue(holdRecorder.postedButtons.isEmpty)
        XCTAssertEqual(holdExecutor.postedEvents, 0)
    }

    func testDockAXPressTimeoutFailsClosedWhenPrePressFrontmostIsUnknownUnlessNewTargetPIDLaunches() {
        let finder = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.finder",
            localizedName: "Finder",
            pid: 100
        )
        let safari = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.Safari",
            localizedName: "Safari",
            pid: 200
        )
        let notes = DesktopInput.DockAppIdentity(
            bundleID: "com.apple.Notes",
            localizedName: "Notes",
            pid: 300
        )

        // 1. `prePressSnapshot == nil` + target frontmost after -> fail closed as `.pressTimedOut`.
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: safari,
                prePressSnapshot: nil,
                postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
            ),
            .pressTimedOut
        )

        // 2. Known running list containing target, but `pre.frontmost == nil` (unknown before)
        //    + target frontmost after with NO new PID -> fail closed as `.pressTimedOut`.
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: safari,
                prePressSnapshot: .init(frontmost: nil, running: [finder, safari]),
                postPressSnapshotProvider: { .init(frontmost: safari, running: [finder, safari]) }
            ),
            .pressTimedOut
        )

        // 3. Both `pre.frontmost == nil` and `pre.running == []` (completely unknown pre-state) -> `.pressTimedOut`.
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: safari,
                prePressSnapshot: .init(frontmost: nil, running: []),
                postPressSnapshotProvider: { .init(frontmost: safari, running: [safari]) }
            ),
            .pressTimedOut
        )

        // 4. Positive control: `pre.frontmost == nil`, known non-empty `pre.running == [finder]`
        //    (target not running before), and a newly launched target PID (`300`) appears after -> `.pressed`.
        XCTAssertEqual(
            VirtualInput.classifyDockAXPressResult(
                .cannotComplete,
                targetApp: notes,
                prePressSnapshot: .init(frontmost: nil, running: [finder]),
                postPressSnapshotProvider: { .init(frontmost: notes, running: [finder, notes]) }
            ),
            .pressed
        )
    }
}
