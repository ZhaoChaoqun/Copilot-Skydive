import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class MultiDisplayCoordinatorTests: XCTestCase {

    // MARK: - 1. Verbatim Error Descriptions & Constants

    func testStaleDisplayInputErrorVerbatimDescriptions() {
        XCTAssertEqual(
            StaleDisplayInputError.noCurrentDisplayPicture.errorDescription,
            "Skipped command without a current display picture."
        )
        XCTAssertEqual(
            StaleDisplayInputError.pointerChangedDisplays.errorDescription,
            "The pointer changed displays. Wait for a fresh picture."
        )
        XCTAssertEqual(
            StaleDisplayInputError.pointerOutsideActiveDisplay.errorDescription,
            "The pointer is outside the active display. Use an absolute move on the main view first."
        )
        XCTAssertEqual(
            StaleDisplayInputError.moveOutsideAnyDisplay.errorDescription,
            "Mouse move must end within a display."
        )
        XCTAssertEqual(
            StaleDisplayInputError.selectedDisplayUnavailable.errorDescription,
            "The selected display is no longer available."
        )
        XCTAssertEqual(
            HeldDisplayCrossing.releasedHeldInputNotice,
            "Released held input while waiting for a new display frame."
        )
        XCTAssertEqual(
            HeldDisplayCrossing.postSwitchRecoveryPrompt,
            "Continue the unfinished tasks silently using the new picture. The display changed, and earlier actions may already have taken effect. Verify their effects before repeating an action and use only current coordinates."
        )
    }

    // MARK: - 2. DisplayFrameFence Switch Lifecycle

    func testDisplayFrameFenceSwitchLifecycleDropsRetiringFramesAndUnlocksOnPendingFrame() throws {
        var fence = DisplayFrameFence(initialDisplayID: 1)
        XCTAssertEqual(fence.displayGeneration, 1)
        XCTAssertEqual(fence.activeDisplayID, 1)
        XCTAssertEqual(fence.cursorDisplayID, 1)
        XCTAssertNil(fence.pendingDisplayID)
        XCTAssertNil(fence.retiringDisplayID)
        XCTAssertFalse(fence.holdingDisplaySwitchFrames)
        XCTAssertFalse(fence.isPeekingDisplay)
        XCTAssertFalse(fence.committedDisplaySwitch)

        // Commands valid on initial generation when a current picture exists
        XCTAssertNoThrow(try fence.validateCommand(frameGeneration: 1, hasCurrentPicture: true))

        // Command without a current picture fails with verbatim error
        XCTAssertThrowsError(try fence.validateCommand(frameGeneration: 1, hasCurrentPicture: false)) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .noCurrentDisplayPicture)
            XCTAssertEqual(error.localizedDescription, "Skipped command without a current display picture.")
        }

        // Begin non-peek switch from display 1 -> display 2
        let newGen = fence.beginSwitch(to: 2, isPeek: false)
        XCTAssertEqual(newGen, 2)
        XCTAssertEqual(fence.displayGeneration, 2)
        XCTAssertEqual(fence.activeDisplayID, 1)
        XCTAssertEqual(fence.cursorDisplayID, 2)
        XCTAssertEqual(fence.pendingDisplayID, 2)
        XCTAssertEqual(fence.retiringDisplayID, 1)
        XCTAssertTrue(fence.holdingDisplaySwitchFrames)
        XCTAssertFalse(fence.isPeekingDisplay)
        XCTAssertTrue(fence.committedDisplaySwitch)

        // Frames from older generation are rejected as staleGeneration
        XCTAssertEqual(fence.acceptIncomingFrame(displayID: 2, frameGeneration: 1), .staleGeneration)
        XCTAssertTrue(fence.holdingDisplaySwitchFrames)

        // Retiring frames from display 1 are dropped
        XCTAssertEqual(fence.acceptIncomingFrame(displayID: 1, frameGeneration: nil), .droppedRetiringFrame)
        XCTAssertEqual(fence.acceptIncomingFrame(displayID: 1, frameGeneration: 2), .droppedRetiringFrame)

        // Unrelated display frames while holding are dropped
        XCTAssertEqual(fence.acceptIncomingFrame(displayID: 3, frameGeneration: 2), .droppedWhileHoldingSwitch)

        // Commands while holding switch frames throw pointerChangedDisplays
        XCTAssertThrowsError(try fence.validateCommand(frameGeneration: 2, hasCurrentPicture: true)) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .pointerChangedDisplays)
            XCTAssertEqual(error.localizedDescription, "The pointer changed displays. Wait for a fresh picture.")
        }
        XCTAssertThrowsError(try fence.validateCommand(frameGeneration: 1, hasCurrentPicture: true)) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .pointerChangedDisplays)
        }

        // First frame of pending display 2 unlocks the fence
        XCTAssertEqual(fence.acceptIncomingFrame(displayID: 2, frameGeneration: 2), .accepted)
        XCTAssertFalse(fence.holdingDisplaySwitchFrames)
        XCTAssertEqual(fence.activeDisplayID, 2)
        XCTAssertNil(fence.pendingDisplayID)
        XCTAssertNil(fence.retiringDisplayID)

        // Stale generation command still fails, current generation command succeeds
        XCTAssertThrowsError(try fence.validateCommand(frameGeneration: 1, hasCurrentPicture: true)) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .pointerChangedDisplays)
        }
        XCTAssertNoThrow(try fence.validateCommand(frameGeneration: 2, hasCurrentPicture: true))
        XCTAssertNoThrow(try fence.validateCommand(frameGeneration: nil, hasCurrentPicture: true))
    }

    func testDisplayFrameFenceSameDisplaySwitchDoesNotIncrementGeneration() {
        var fence = DisplayFrameFence(initialDisplayID: 10)
        let gen = fence.beginSwitch(to: 10, isPeek: false)
        XCTAssertEqual(gen, 1)
        XCTAssertEqual(fence.displayGeneration, 1)
        XCTAssertFalse(fence.holdingDisplaySwitchFrames)
        XCTAssertEqual(fence.activeDisplayID, 10)
        XCTAssertEqual(fence.cursorDisplayID, 10)
    }

    // MARK: - 3. Peek Without Moving Real Mouse

    func testThumbnailHoverAndClickPeekDoesNotMoveRealCursor() {
        let coordinator = MultiDisplayCoordinator(initialDisplayID: 1)

        // Moving into thumbnail sets ThumbnailPointer and does NOT move real cursor
        let thumbPoint = CGPoint(x: 1320, y: 120)
        let moveDecision = coordinator.routeMove(
            compositePoint: thumbPoint,
            target: .thumbnail(displayID: 2),
            hasHeldInputs: false
        )
        XCTAssertEqual(moveDecision, .moveThumbnailPointer(displayID: 2, compositePoint: thumbPoint))
        XCTAssertTrue(coordinator.thumbnailPointer.isActive)
        XCTAssertEqual(coordinator.thumbnailPointer.hoveredDisplayID, 2)
        XCTAssertEqual(coordinator.thumbnailPointer.lastCompositePoint, thumbPoint)
        XCTAssertNil(coordinator.thumbnailPointer.dragPeekSourceDisplayID)
        XCTAssertEqual(coordinator.snapshot().cursorDisplayID, 1)
        XCTAssertEqual(coordinator.snapshot().activeDisplayID, 1)

        // Clicking thumbnail peeks display 2 WITHOUT changing cursorDisplayID
        let clickDecision = coordinator.routeClick(hasHeldInputs: false)
        XCTAssertEqual(
            clickDecision,
            .peekDisplay(displayID: 2, newGeneration: 2, releaseHeldInputs: false, notice: nil)
        )
        XCTAssertFalse(coordinator.thumbnailPointer.isActive)

        let duringPeek = coordinator.snapshot()
        XCTAssertEqual(duringPeek.displayGeneration, 2)
        XCTAssertTrue(duringPeek.isPeekingDisplay)
        XCTAssertTrue(duringPeek.holdingDisplaySwitchFrames)
        XCTAssertEqual(duringPeek.pendingDisplayID, 2)
        XCTAssertEqual(duringPeek.cursorDisplayID, 1)
        XCTAssertFalse(duringPeek.committedDisplaySwitch)

        // Accepting display 2 frame completes the peek while keeping real cursor on display 1
        XCTAssertEqual(coordinator.acceptFrame(displayID: 2, frameGeneration: 2), .accepted)
        let afterFrame = coordinator.snapshot()
        XCTAssertEqual(afterFrame.activeDisplayID, 2)
        XCTAssertEqual(afterFrame.cursorDisplayID, 1)
        XCTAssertTrue(afterFrame.isPeekingDisplay)
        XCTAssertFalse(afterFrame.holdingDisplaySwitchFrames)

        // Clicking without an active thumbnail clicks at the real cursor display
        XCTAssertEqual(coordinator.routeClick(hasHeldInputs: false), .clickRealCursor(displayID: 1))
    }

    // MARK: - 4. Commit Display Switch on Main View Move

    func testCommitDisplaySwitchOnMainViewMoveAfterPeek() {
        let coordinator = MultiDisplayCoordinator(initialDisplayID: 1)

        // Hover and click thumbnail for display 2, then accept its frame
        _ = coordinator.routeMove(
            compositePoint: CGPoint(x: 1300, y: 100),
            target: .thumbnail(displayID: 2),
            hasHeldInputs: false
        )
        _ = coordinator.routeClick(hasHeldInputs: false)
        XCTAssertEqual(coordinator.acceptFrame(displayID: 2, frameGeneration: 2), .accepted)
        XCTAssertEqual(
            coordinator.consumePendingRecoveryNotice(),
            HeldDisplayCrossing.postSwitchRecoveryPrompt
        )
        XCTAssertNil(coordinator.consumePendingRecoveryNotice())

        // Move inside display 2's main view commits the cursor to display 2
        let localPoint = CGPoint(x: 420, y: 310)
        let commitDecision = coordinator.routeMove(
            compositePoint: localPoint,
            hitRegion: .mainView(displayID: 2, localPicturePoint: localPoint),
            hasHeldInputs: false
        )
        XCTAssertEqual(
            commitDecision,
            .moveRealCursor(
                displayID: 2,
                localPicturePoint: localPoint,
                committedDisplaySwitch: true,
                releaseHeldInputs: false,
                notice: nil
            )
        )

        let committed = coordinator.snapshot()
        XCTAssertEqual(committed.activeDisplayID, 2)
        XCTAssertEqual(committed.cursorDisplayID, 2)
        XCTAssertFalse(committed.isPeekingDisplay)
        XCTAssertTrue(committed.committedDisplaySwitch)
        XCTAssertFalse(committed.holdingDisplaySwitchFrames)

        // Recovery prompt is queued and consumed once
        XCTAssertEqual(
            coordinator.consumePendingRecoveryNotice(),
            HeldDisplayCrossing.postSwitchRecoveryPrompt
        )
        XCTAssertNil(coordinator.consumePendingRecoveryNotice())

        // Subsequent move on display 2 main view does not re-commit or re-queue recovery notice
        let nextPoint = CGPoint(x: 500, y: 350)
        let steadyDecision = coordinator.routeMove(
            compositePoint: nextPoint,
            hitRegion: .mainView(displayID: 2, localPicturePoint: nextPoint),
            hasHeldInputs: false
        )
        XCTAssertEqual(
            steadyDecision,
            .moveRealCursor(
                displayID: 2,
                localPicturePoint: nextPoint,
                committedDisplaySwitch: false,
                releaseHeldInputs: false,
                notice: nil
            )
        )
        XCTAssertNil(coordinator.consumePendingRecoveryNotice())

        // Moving into composite layout gap is rejected
        let gapDecision = coordinator.routeMove(
            compositePoint: CGPoint(x: 1205, y: 50),
            hitRegion: .gap,
            hasHeldInputs: false
        )
        XCTAssertEqual(gapDecision, .reject(.moveOutsideAnyDisplay))
    }

    // MARK: - 5. Held Input Crossing Safety

    func testHeldInputCrossingReleasesHeldInputsOnPeekAndPhysicalCrossing() {
        let coordinator = MultiDisplayCoordinator(initialDisplayID: 1)

        // Drag-hover over thumbnail records dragPeekSourceDisplayID
        let hoverDecision = coordinator.routeMove(
            compositePoint: CGPoint(x: 1350, y: 200),
            target: .thumbnail(displayID: 2),
            hasHeldInputs: true
        )
        XCTAssertEqual(
            hoverDecision,
            .moveThumbnailPointer(displayID: 2, compositePoint: CGPoint(x: 1350, y: 200))
        )
        XCTAssertEqual(coordinator.thumbnailPointer.dragPeekSourceDisplayID, 1)

        // Clicking thumbnail with held inputs signals release and verbatim notice
        let peekDecision = coordinator.routeClick(hasHeldInputs: true)
        XCTAssertEqual(
            peekDecision,
            .peekDisplay(
                displayID: 2,
                newGeneration: 2,
                releaseHeldInputs: true,
                notice: "Released held input while waiting for a new display frame."
            )
        )

        // Complete peek frame and then test physical cursor crossing from display 1 -> display 3
        XCTAssertEqual(coordinator.acceptFrame(displayID: 2, frameGeneration: 2), .accepted)
        _ = coordinator.consumePendingRecoveryNotice()

        // Move back to main view on display 2 to commit cursor to display 2 with held inputs
        let commitWithHeld = coordinator.routeMove(
            compositePoint: CGPoint(x: 100, y: 100),
            hitRegion: .mainView(displayID: 2, localPicturePoint: CGPoint(x: 100, y: 100)),
            hasHeldInputs: true
        )
        XCTAssertEqual(
            commitWithHeld,
            .moveRealCursor(
                displayID: 2,
                localPicturePoint: CGPoint(x: 100, y: 100),
                committedDisplaySwitch: true,
                releaseHeldInputs: true,
                notice: "Released held input while waiting for a new display frame."
            )
        )
        _ = coordinator.consumePendingRecoveryNotice()

        // Physical cursor crosses from display 2 -> display 3 while holding inputs
        let crossing = coordinator.handlePhysicalCursorCrossedDisplay(to: 3, hasHeldInputs: true)
        XCTAssertEqual(
            crossing,
            HeldDisplayCrossing(
                fromDisplayID: 2,
                toDisplayID: 3,
                didLeaveDisplay: true,
                shouldReleaseHeldInputs: true,
                notice: "Released held input while waiting for a new display frame."
            )
        )
        XCTAssertTrue(coordinator.snapshot().holdingDisplaySwitchFrames)
        XCTAssertEqual(coordinator.snapshot().pendingDisplayID, 3)
        XCTAssertEqual(coordinator.snapshot().cursorDisplayID, 3)
        XCTAssertEqual(
            coordinator.consumePendingRecoveryNotice(),
            HeldDisplayCrossing.postSwitchRecoveryPrompt
        )

        // Crossing to the same display is a no-op
        XCTAssertNil(coordinator.handlePhysicalCursorCrossedDisplay(to: 3, hasHeldInputs: true))

        // Crossing while singleDisplayLocked is ignored
        let lockedCoordinator = MultiDisplayCoordinator(
            initialDisplayID: 1,
            singleDisplayLocked: true,
            lockedDisplayID: 1
        )
        XCTAssertNil(lockedCoordinator.handlePhysicalCursorCrossedDisplay(to: 2, hasHeldInputs: true))
        XCTAssertEqual(lockedCoordinator.snapshot().cursorDisplayID, 1)
        XCTAssertFalse(lockedCoordinator.snapshot().holdingDisplaySwitchFrames)
    }

    // MARK: - 6. Relative Move Validation

    func testValidateRelativeMoveThrowsExactVerbatimErrors() {
        let coordinator = MultiDisplayCoordinator(initialDisplayID: 1)
        let display1Bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display2Bounds = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let onlineBounds = [display1Bounds, display2Bounds]

        // Valid relative move within active display
        XCTAssertNoThrow(
            try coordinator.validateRelativeMove(
                currentCursorPoint: CGPoint(x: 500, y: 400),
                activeDisplayBounds: display1Bounds,
                targetPoint: CGPoint(x: 600, y: 450),
                onlineDisplayBounds: onlineBounds
            )
        )

        // Valid relative move crossing into another online display
        XCTAssertNoThrow(
            try coordinator.validateRelativeMove(
                currentCursorPoint: CGPoint(x: 1400, y: 400),
                activeDisplayBounds: display1Bounds,
                targetPoint: CGPoint(x: 1500, y: 400),
                onlineDisplayBounds: onlineBounds
            )
        )

        // Current cursor outside active display throws pointerOutsideActiveDisplay
        XCTAssertThrowsError(
            try coordinator.validateRelativeMove(
                currentCursorPoint: CGPoint(x: 1600, y: 400),
                activeDisplayBounds: display1Bounds,
                targetPoint: CGPoint(x: 1650, y: 400),
                onlineDisplayBounds: onlineBounds
            )
        ) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .pointerOutsideActiveDisplay)
            XCTAssertEqual(
                error.localizedDescription,
                "The pointer is outside the active display. Use an absolute move on the main view first."
            )
        }

        // Target point outside all online displays throws moveOutsideAnyDisplay
        XCTAssertThrowsError(
            try coordinator.validateRelativeMove(
                currentCursorPoint: CGPoint(x: 500, y: 400),
                activeDisplayBounds: display1Bounds,
                targetPoint: CGPoint(x: -50, y: 400),
                onlineDisplayBounds: onlineBounds
            )
        ) { error in
            XCTAssertEqual(error as? StaleDisplayInputError, .moveOutsideAnyDisplay)
            XCTAssertEqual(
                error.localizedDescription,
                "Mouse move must end within a display."
            )
        }
    }

    // MARK: - 7. Hot-Plug Display Disconnect Recovery

    func testHotPlugDisconnectRecoversToMainDisplayAndEmitsVerbatimNotice() {
        let coordinator = MultiDisplayCoordinator(initialDisplayID: 2)

        // Active display 2 disconnects; main display 1 and secondary display 3 remain
        let outcome = coordinator.reconcileOnlineDisplaySummaries(
            [
                .init(displayID: 3, isMain: false),
                .init(displayID: 1, isMain: true)
            ],
            hasHeldInputs: true
        )

        XCTAssertEqual(
            outcome,
            MultiDisplayCoordinator.HotPlugRecoveryOutcome(
                didRecover: true,
                newActiveDisplayID: 1,
                shouldReleaseHeldInputs: true,
                notice: "The selected display is no longer available."
            )
        )

        let snap = coordinator.snapshot()
        XCTAssertTrue(snap.holdingDisplaySwitchFrames)
        XCTAssertEqual(snap.pendingDisplayID, 1)
        XCTAssertEqual(snap.retiringDisplayID, 2)
        XCTAssertEqual(snap.cursorDisplayID, 1)
        XCTAssertEqual(snap.displayGeneration, 2)
        XCTAssertEqual(
            coordinator.consumePendingRecoveryNotice(),
            HeldDisplayCrossing.postSwitchRecoveryPrompt
        )

        // Accept frame for fallback display 1
        XCTAssertEqual(coordinator.acceptFrame(displayID: 1, frameGeneration: 2), .accepted)

        // Unrelated display 3 disconnecting does not trigger recovery
        let noOpOutcome = coordinator.reconcileOnlineDisplaySummaries(
            [.init(displayID: 1, isMain: true)],
            hasHeldInputs: true
        )
        XCTAssertEqual(
            noOpOutcome,
            MultiDisplayCoordinator.HotPlugRecoveryOutcome(
                didRecover: false,
                newActiveDisplayID: 1,
                shouldReleaseHeldInputs: false,
                notice: nil
            )
        )
    }

    func testHotPlugDisconnectRecoversLockedDisplayToFallback() {
        let coordinator = MultiDisplayCoordinator(
            initialDisplayID: 2,
            singleDisplayLocked: true,
            lockedDisplayID: 2
        )

        let outcome = coordinator.reconcileOnlineDisplaySummaries(
            [.init(displayID: 5, isMain: false)],
            hasHeldInputs: false
        )
        XCTAssertTrue(outcome.didRecover)
        XCTAssertEqual(outcome.newActiveDisplayID, 5)
        XCTAssertFalse(outcome.shouldReleaseHeldInputs)
        XCTAssertEqual(outcome.notice, "The selected display is no longer available.")
        XCTAssertEqual(coordinator.lockedDisplayID, 5)
    }

    // MARK: - 8. Phase 4 Tier 2 Prompt & DesktopSession End-to-End Integration

    func testTier2TurnHeaderIncludesMultiDisplaySummaryOnlyWhenActive() {
        let singleState = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-22",
            timeString: "10:00:00",
            monotonicSeconds: 100.0,
            frameTimestampSeconds: 99.9,
            multiDisplaySummary: nil
        )
        let singleHeader = SkydiveSystemPrompt.buildTurnHeader(singleState)
        XCTAssertFalse(singleHeader.contains("Multi-display:"))
        XCTAssertFalse(singleHeader.contains("Display IDs in thumbnail order"))

        let summary = "Display IDs in thumbnail order (left,top,right,bottom in desktop points): 1(0,0,1512,982), 2(1512,0,3432,1080)"
        let multiState = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-22",
            timeString: "10:00:05",
            monotonicSeconds: 105.0,
            frameTimestampSeconds: 104.9,
            displayChangeNotice: HeldDisplayCrossing.postSwitchRecoveryPrompt,
            multiDisplaySummary: summary
        )
        let multiHeader = SkydiveSystemPrompt.buildTurnHeader(multiState)
        XCTAssertTrue(multiHeader.contains(summary))
        XCTAssertTrue(multiHeader.contains("Multi-display:"))
        XCTAssertTrue(multiHeader.contains("red thumbnail border"))
        XCTAssertTrue(multiHeader.contains(HeldDisplayCrossing.postSwitchRecoveryPrompt))
    }

    @MainActor
    func testDesktopSessionMultiDisplayPeekAndCommitFlow() async throws {
        // Use host's real main display ID + a distinct synthetic secondary ID so the test is deterministic on any Mac.
        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: secondaryID, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080), backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 1280 * 4, space: colorSpace, bitmapInfo: bitmapInfo))
        ctx.setFillColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let geom1 = DisplayGeometry(displayID: mainID, originX: 0, originY: 0, screenWidth: 1512, screenHeight: 982, imageWidth: 1280, imageHeight: 720, backingScaleFactor: 2.0)
        let syntheticFrame = CapturedFrame(
            cgImage: cgImage,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom1,
            thumbnail: [],
            capturedAt: CFAbsoluteTimeGetCurrent()
        )

        final class RecordedEvents: @unchecked Sendable {
            var moves: [CGPoint] = []
            var clicks: [CGPoint] = []
        }
        let recorded = RecordedEvents()

        let env = DesktopEnvironment(
            captureFrame: { _ in syntheticFrame },
            clickAction: { pt, _, _, _ in recorded.clicks.append(pt) },
            moveAction: { pt in recorded.moves.append(pt) }
        )
        let state = AppState()
        state.singleDisplayMode = false
        let session = DesktopSession(state: state, environment: env)
        session.onlineDisplaysProvider = { displays }

        let layout = MultiDisplayLayout.compute(
            displays: displays,
            focusedDisplayID: mainID,
            cursorDisplayID: mainID,
            mainImageWidth: 1280,
            mainImageHeight: 720
        )
        let slot2 = try XCTUnwrap(layout.thumbnails.first(where: { $0.displayID == secondaryID }))
        let thumbCenter = CGPoint(x: slot2.slotRect.midX, y: slot2.slotRect.midY)

        // Drive coordinator through session's multiDisplayCoordinator + verify zero real OS movement on thumbnail peek.
        let hoverDecision = session.multiDisplayCoordinator.routeMove(
            compositePoint: thumbCenter,
            hitRegion: layout.hitTest(compositePoint: thumbCenter),
            hasHeldInputs: false
        )
        XCTAssertEqual(
            hoverDecision,
            MultiDisplayCoordinator.PointerMoveDecision.moveThumbnailPointer(
                displayID: secondaryID,
                compositePoint: thumbCenter
            )
        )

        let peekDecision = session.multiDisplayCoordinator.routeClick(hasHeldInputs: false)
        if case .peekDisplay(let targetID, _, let release, _) = peekDecision {
            XCTAssertEqual(targetID, secondaryID)
            XCTAssertFalse(release)
        } else {
            XCTFail("Expected peekDisplay for thumbnail click, got \(peekDecision)")
        }
        XCTAssertTrue(session.multiDisplayCoordinator.snapshot().isPeekingDisplay)
        XCTAssertTrue(recorded.moves.isEmpty)
        XCTAssertTrue(recorded.clicks.isEmpty)

        // Accept the peeked display frame so mainView belongs to secondaryID, then move inside main view to commit.
        _ = session.multiDisplayCoordinator.acceptFrame(displayID: secondaryID)
        let peekedLayout = MultiDisplayLayout.compute(
            displays: displays,
            focusedDisplayID: secondaryID,
            cursorDisplayID: mainID,
            mainImageWidth: 1280,
            mainImageHeight: 720
        )
        let mainPt = CGPoint(x: 400, y: 300)
        let commitDecision = session.multiDisplayCoordinator.routeMove(
            compositePoint: mainPt,
            hitRegion: peekedLayout.hitTest(compositePoint: mainPt),
            hasHeldInputs: false
        )
        if case .moveRealCursor(let targetDisplay, let localPt, let committed, _, _) = commitDecision {
            XCTAssertEqual(targetDisplay, secondaryID)
            XCTAssertTrue(committed)
            XCTAssertEqual(localPt, mainPt)
        } else {
            XCTFail("Expected moveRealCursor on main view, got \(commitDecision)")
        }
        XCTAssertFalse(session.multiDisplayCoordinator.snapshot().isPeekingDisplay)
    }
}
