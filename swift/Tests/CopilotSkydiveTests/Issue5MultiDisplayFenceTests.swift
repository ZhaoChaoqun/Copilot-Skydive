import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue5MultiDisplayFenceTests: XCTestCase {

    // MARK: - Helpers

    private func makeDisplayFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        fillRed: CGFloat = 0.2,
        frameGeneration: UInt64 = 0
    ) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: imageWidth,
                height: imageHeight,
                bitsPerComponent: 8,
                bytesPerRow: imageWidth * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: fillRed, green: 0.3, blue: 0.4, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: screenRect.minX,
            originY: screenRect.minY,
            screenWidth: screenRect.width,
            screenHeight: screenRect.height,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [],
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: frameGeneration
        )
    }

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.issue5.fence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    // MARK: - P1 #2: MultiDisplayCoordinator.validateCommand & validateRelativeMove + Peek relative-move guard

    @MainActor
    func testDesktopSessionValidatesCommandFenceAndRejectsMidSwitchAndStaleCommands() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        state.singleDisplayMode = false

        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: display1Rect, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: secondaryID, bounds: display2Rect, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let frame1 = try makeDisplayFrame(displayID: mainID, screenRect: display1Rect)
        let recordedMoves = SharedLockedBox<[CGPoint]>([])
        let recordedClicks = SharedLockedBox<[CGPoint]>([])
        let recordedScrolls = SharedLockedBox<Int>(0)

        let env = DesktopEnvironment(
            captureFrame: { _ in frame1 },
            clickAction: { pt, _, _, _ in recordedClicks.mutate { $0.append(pt) } },
            moveAction: { pt in recordedMoves.mutate { $0.append(pt) } },
            scrollAction: { _, _, _ in recordedScrolls.mutate { $0 += 1 } }
        )
        let session = DesktopSession(state: state, environment: env)
        session.onlineDisplaysProvider = { displays }

        // Initial capture establishes multi-display composite layout at displayGeneration == 1.
        let initialFrame = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertNotNil(initialFrame)
        let layout = try XCTUnwrap(session.lastMultiDisplayLayout)
        XCTAssertTrue(layout.isMultiDisplay)
        let slot2 = try XCTUnwrap(layout.thumbnails.first(where: { $0.displayID == secondaryID }))

        // Hover secondary display thumbnail and click to initiate Peek (fence now holds switch frames at gen 2).
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(
                kind: .move,
                point: SkydiveAppEvent.Point(x: Double(slot2.slotRect.midX), y: Double(slot2.slotRect.midY))
            )
        )
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
        )
        XCTAssertTrue(session.multiDisplayCoordinator.snapshot().holdingDisplaySwitchFrames)
        XCTAssertTrue(recordedMoves.value.isEmpty)
        XCTAssertTrue(recordedClicks.value.isEmpty)

        // All pointer/display-targeted commands while holding switch frames must fail with pointerChangedDisplays.
        let blockedCommands: [SkydiveAppEvent.Command] = [
            SkydiveAppEvent.Command(kind: .move, point: SkydiveAppEvent.Point(x: 400, y: 300)),
            SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1),
            SkydiveAppEvent.Command(kind: .hold, button: .left),
            SkydiveAppEvent.Command(kind: .scroll, scrollDY: -120, scrollDX: 0),
            SkydiveAppEvent.Command(kind: .confirm, point: SkydiveAppEvent.Point(x: 400, y: 300), durationMs: 1000)
        ]
        for cmd in blockedCommands {
            do {
                _ = try await session.executeSingleCommandForTesting(cmd)
                XCTFail("Expected pointerChangedDisplays for \(cmd.kind.rawValue) while holding switch frames")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .pointerChangedDisplays)
                XCTAssertEqual(err.errorDescription, "The pointer changed displays. Wait for a fresh picture.")
            }
        }
        XCTAssertTrue(recordedMoves.value.isEmpty)
        XCTAssertTrue(recordedClicks.value.isEmpty)
        XCTAssertEqual(recordedScrolls.value, 0)

        // Even after fence unlocks on coordinator, a stale latestFrame (gen 1 != gen 2) must still be rejected.
        XCTAssertEqual(session.multiDisplayCoordinator.acceptFrame(displayID: secondaryID, frameGeneration: 2), .accepted)
        XCTAssertFalse(session.multiDisplayCoordinator.snapshot().holdingDisplaySwitchFrames)
        do {
            _ = try await session.executeSingleCommandForTesting(
                SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
            )
            XCTFail("Expected pointerChangedDisplays for stale generation frame")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .pointerChangedDisplays)
        }
    }

    @MainActor
    func testDesktopSessionRelativeMoveRejectedWhilePeekingAndValidatedAgainstOnlineDisplayBounds() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        state.singleDisplayMode = false

        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: display1Rect, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: secondaryID, bounds: display2Rect, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let frame1 = try makeDisplayFrame(displayID: mainID, screenRect: display1Rect, fillRed: 0.1)
        let frame2 = try makeDisplayFrame(displayID: secondaryID, screenRect: display2Rect, fillRed: 0.8)
        let nextFrameBox = SharedLockedBox<CapturedFrame>(frame1)
        let recordedMoves = SharedLockedBox<[CGPoint]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in nextFrameBox.value },
            moveAction: { pt in recordedMoves.mutate { $0.append(pt) } }
        )
        let session = DesktopSession(state: state, environment: env)
        session.onlineDisplaysProvider = { displays }

        // Capture Display 1, hover & click Display 2 thumbnail to peek, then capture Display 2 frame.
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        let layout1 = try XCTUnwrap(session.lastMultiDisplayLayout)
        let slot2 = try XCTUnwrap(layout1.thumbnails.first(where: { $0.displayID == secondaryID }))

        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(
                kind: .move,
                point: SkydiveAppEvent.Point(x: Double(slot2.slotRect.midX), y: Double(slot2.slotRect.midY))
            )
        )
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
        )

        nextFrameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertTrue(session.multiDisplayCoordinator.snapshot().isPeekingDisplay)
        XCTAssertFalse(session.multiDisplayCoordinator.snapshot().holdingDisplaySwitchFrames)

        // 1. Relative move while peeking MUST be rejected so pointer never moves on the old display.
        do {
            _ = try await session.executeSingleCommandForTesting(
                SkydiveAppEvent.Command(
                    kind: .move,
                    point: SkydiveAppEvent.Point(x: 20, y: 10, relativeX: true, relativeY: true)
                )
            )
            XCTFail("Relative move while peeking must throw pointerOutsideActiveDisplay")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .pointerOutsideActiveDisplay)
            XCTAssertEqual(
                err.errorDescription,
                "The pointer is outside the active display. Use an absolute move on the main view first."
            )
        }
        XCTAssertTrue(recordedMoves.value.isEmpty)

        // 2. Commit display switch with an absolute move on Display 2's main view.
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(
                kind: .move,
                point: SkydiveAppEvent.Point(x: 400, y: 300, relativeX: false, relativeY: false)
            )
        )
        XCTAssertFalse(session.multiDisplayCoordinator.snapshot().isPeekingDisplay)
        XCTAssertEqual(recordedMoves.value.count, 1)
        XCTAssertTrue(display2Rect.contains(recordedMoves.value[0]))

        // 3. Valid relative move inside Display 2 succeeds.
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(
                kind: .move,
                point: SkydiveAppEvent.Point(x: 30, y: 20, relativeX: true, relativeY: true)
            )
        )
        XCTAssertEqual(recordedMoves.value.count, 2)

        // 4. Relative move ending outside all online displays throws mouseMoveMustEndWithinDisplay.
        do {
            _ = try await session.executeSingleCommandForTesting(
                SkydiveAppEvent.Command(
                    kind: .move,
                    point: SkydiveAppEvent.Point(x: 5000, y: 0, relativeX: true, relativeY: true)
                )
            )
            XCTFail("Out-of-bounds relative move must throw mouseMoveMustEndWithinDisplay")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .mouseMoveMustEndWithinDisplay)
            XCTAssertEqual(err.errorDescription, "Mouse move must end within a display.")
        }
        XCTAssertEqual(recordedMoves.value.count, 2)
    }

    // MARK: - P1 #3: DisplayThumbnailSource.invalidateAll() on topology changes & screen notification

    @MainActor
    func testDisplayThumbnailSourceInvalidatedOnTopologyChangeHotPlugAndScreenNotification() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        state.singleDisplayMode = false

        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let display1 = DisplayDescriptor(
            displayID: mainID,
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            backingScaleFactor: 2.0,
            isMain: true,
            name: "Built-in"
        )
        let display2A = DisplayDescriptor(
            displayID: secondaryID,
            bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 2.0,
            isMain: false,
            name: "External"
        )
        let display2B = DisplayDescriptor(
            displayID: secondaryID,
            bounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 2.0,
            isMain: false,
            name: "External"
        )

        let frame1 = try makeDisplayFrame(displayID: mainID, screenRect: display1.bounds)
        let topologies = SharedLockedBox<[DisplayDescriptor]>([display1, display2A])

        let env = DesktopEnvironment(captureFrame: { _ in frame1 })
        let session = DesktopSession(state: state, environment: env)
        session.onlineDisplaysProvider = { topologies.value }

        // Seed thumbnail cache for secondary display.
        session.thumbnailSource.storeThumbnail(frame1.cgImage, for: secondaryID)
        let epoch0 = session.thumbnailSource.currentEpoch
        XCTAssertNotNil(session.thumbnailSource.cachedThumbnails(for: [secondaryID])[secondaryID])

        // Capture #1 and #2 with unchanged topology must NOT spuriously invalidate cache.
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertEqual(session.thumbnailSource.currentEpoch, epoch0)
        XCTAssertNotNil(session.thumbnailSource.cachedThumbnails(for: [secondaryID])[secondaryID])

        // Rearranging display bounds triggers invalidateAll().
        topologies.value = [display1, display2B]
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        let epochAfterRearrange = session.thumbnailSource.currentEpoch
        XCTAssertGreaterThan(epochAfterRearrange, epoch0)
        XCTAssertTrue(session.thumbnailSource.cachedThumbnails(for: [secondaryID]).isEmpty)

        // Disconnecting secondary display triggers invalidateAll().
        session.thumbnailSource.storeThumbnail(frame1.cgImage, for: secondaryID)
        XCTAssertNotNil(session.thumbnailSource.cachedThumbnails(for: [secondaryID])[secondaryID])
        topologies.value = [display1]
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        let epochAfterDisconnect = session.thumbnailSource.currentEpoch
        XCTAssertGreaterThan(epochAfterDisconnect, epochAfterRearrange)
        XCTAssertTrue(session.thumbnailSource.cachedThumbnails(for: [secondaryID]).isEmpty)

        // Posting NSApplication.didChangeScreenParametersNotification immediately invalidates cache.
        session.thumbnailSource.storeThumbnail(frame1.cgImage, for: secondaryID)
        XCTAssertNotNil(session.thumbnailSource.cachedThumbnails(for: [secondaryID])[secondaryID])
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertGreaterThan(session.thumbnailSource.currentEpoch, epochAfterDisconnect)
        XCTAssertTrue(session.thumbnailSource.cachedThumbnails(for: [secondaryID]).isEmpty)
    }

    // MARK: - P2 #5: Physical cursor display crossing evaluated BEFORE capturing rawFrame

    @MainActor
    func testCaptureLatestFrameChecksPhysicalCursorCrossingBeforeCapture() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        state.singleDisplayMode = false
        state.followsDisplays = true

        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: display1Rect, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: secondaryID, bounds: display2Rect, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let frame1 = try makeDisplayFrame(displayID: mainID, screenRect: display1Rect, fillRed: 0.1)
        let frame2 = try makeDisplayFrame(displayID: secondaryID, screenRect: display2Rect, fillRed: 0.9)

        let physicalDisplayBox = SharedLockedBox<CGDirectDisplayID>(mainID)
        let observedFenceDuringCapture = SharedLockedBox<DisplayFrameFence?>(nil)
        let observedHeldCountDuringCapture = SharedLockedBox<Int>(-1)
        let coordinatorBox = SharedLockedBox<MultiDisplayCoordinator?>(nil)
        let executorBox = SharedLockedBox<CommandExecutor?>(nil)

        let env = DesktopEnvironment(
            captureFrame: { _ in
                let fence = coordinatorBox.value?.snapshot()
                observedFenceDuringCapture.value = fence
                if let s = executorBox.value?.state {
                    observedHeldCountDuringCapture.value =
                        s.heldModifierNames.count + s.heldRegularKeyNames.count + s.heldMouseButtonNames.count
                }
                let targetID = fence?.pendingDisplayID ?? fence?.activeDisplayID ?? mainID
                return targetID == secondaryID ? frame2 : frame1
            }
        )

        let session = DesktopSession(state: state, environment: env)
        coordinatorBox.value = session.multiDisplayCoordinator
        executorBox.value = session.commandExecutor
        session.onlineDisplaysProvider = { displays }
        session.physicalCursorDisplayProvider = { physicalDisplayBox.value }

        // Initial capture on Display 1.
        let first = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertEqual(first?.geometry.displayID, mainID)
        XCTAssertEqual(state.activeCapturedDisplayID, mainID)

        // Hold a modifier key, then move physical cursor to Display 2 before next capture.
        _ = try await session.executeCommandForTesting(SkydiveAppEvent.Command(kind: .hold, keyToken: "shift"))
        XCTAssertEqual(session.commandExecutor.state.heldModifierNames, ["shift"])

        physicalDisplayBox.value = secondaryID
        let second = await session.captureLatestFrameForTesting(forceFresh: true)

        // Crossing MUST have transitioned the fence and released held inputs BEFORE captureFrame ran.
        let fenceInCapture = try XCTUnwrap(observedFenceDuringCapture.value)
        XCTAssertTrue(fenceInCapture.holdingDisplaySwitchFrames)
        XCTAssertEqual(fenceInCapture.pendingDisplayID, secondaryID)
        XCTAssertEqual(fenceInCapture.cursorDisplayID, secondaryID)
        XCTAssertEqual(observedHeldCountDuringCapture.value, 0, "Held inputs must be released before capturing the new display frame")

        // The very same capture call must return Display 2's frame and leave the fence unlocked on Display 2.
        XCTAssertEqual(second?.geometry.displayID, secondaryID)
        XCTAssertEqual(state.activeCapturedDisplayID, secondaryID)
        XCTAssertFalse(session.multiDisplayCoordinator.snapshot().holdingDisplaySwitchFrames)
        XCTAssertEqual(session.multiDisplayCoordinator.snapshot().activeDisplayID, secondaryID)
    }

    @MainActor
    func testLiveRelativeMovePrefersLiveCursorOverStaleCachedPointerAfterPhysicalCrossing() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        state.singleDisplayMode = false
        state.followsDisplays = true

        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 100
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: display1Rect, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: secondaryID, bounds: display2Rect, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let frame1 = try makeDisplayFrame(displayID: mainID, screenRect: display1Rect, fillRed: 0.1)
        let frame2 = try makeDisplayFrame(displayID: secondaryID, screenRect: display2Rect, fillRed: 0.8)
        let nextFrameBox = SharedLockedBox<CapturedFrame>(frame1)
        let physicalDisplayBox = SharedLockedBox<CGDirectDisplayID>(mainID)
        let liveCursorBox = SharedLockedBox<CGPoint>(CGPoint(x: 400, y: 300))

        // No moveAction / moveActionWithSpeed hooks — exercises live OS cursor precedence path.
        let env = DesktopEnvironment(captureFrame: { _ in nextFrameBox.value })
        let session = DesktopSession(state: state, environment: env)
        session.onlineDisplaysProvider = { displays }
        session.physicalCursorDisplayProvider = { physicalDisplayBox.value }
        session.liveCursorProvider = { liveCursorBox.value }

        // 1. Capture Display 1 and execute a programmatic absolute move so `lastPointerScreenPoint` caches Display 1.
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(
                kind: .move,
                point: SkydiveAppEvent.Point(x: 400, y: 300, relativeX: false, relativeY: false)
            )
        )
        let cachedOnDisplay1 = await waitUntil {
            await MainActor.run {
                guard let pt = session.lastPointerScreenPoint else { return false }
                return display1Rect.contains(pt)
            }
        }
        XCTAssertTrue(cachedOnDisplay1, "Precondition: lastPointerScreenPoint must hold stale Display 1 coordinates")

        // 2. User physically moves mouse to Display 2; capture switches active display to Display 2.
        physicalDisplayBox.value = secondaryID
        liveCursorBox.value = CGPoint(x: 2000, y: 500)
        nextFrameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertEqual(state.activeCapturedDisplayID, secondaryID)
        XCTAssertTrue(
            display1Rect.contains(try XCTUnwrap(session.lastPointerScreenPoint)),
            "Precondition: lastPointerScreenPoint still holds stale Display 1 coordinates"
        )

        // 3. Enable live OS event mode (`postEvents == true`) while intercepting final executor dispatch
        //    so real OS cursor events are never posted during the test.
        var liveSettings = session.commandExecutor.settings
        liveSettings.postEvents = true
        session.commandExecutor.updateSettings(liveSettings)

        var executedLiveCommands: [SkydiveAppEvent.Command] = []
        session.executeCommandOverrideForTesting = { cmd in
            executedLiveCommands.append(cmd)
            return DesktopInput.CompletedCommand(command: cmd, summary: "Executed live \(cmd.kind.rawValue).")
        }

        // Valid relative move +30,+20 on Display 2 must succeed using the live Display 2 cursor.
        let relMove = SkydiveAppEvent.Command(
            kind: .move,
            point: SkydiveAppEvent.Point(x: 30, y: 20, relativeX: true, relativeY: true)
        )
        let completed = try await session.executeSingleCommandForTesting(relMove)
        XCTAssertEqual(completed.command.kind, .move)
        XCTAssertEqual(executedLiveCommands.count, 1)

        // 4. Negative check: if live cursor actually sits outside Display 2, relative move is still rejected.
        liveCursorBox.value = CGPoint(x: 400, y: 300)
        do {
            _ = try await session.executeSingleCommandForTesting(relMove)
            XCTFail("Expected pointerOutsideActiveDisplay when live cursor is outside active Display 2")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .pointerOutsideActiveDisplay)
        }
        XCTAssertEqual(executedLiveCommands.count, 1)

        // 5. Synthetic mode (`postEvents == false`) falls back to cached `lastPointerScreenPoint` (Display 1).
        liveCursorBox.value = CGPoint(x: 2000, y: 500)
        liveSettings.postEvents = false
        session.commandExecutor.updateSettings(liveSettings)
        do {
            _ = try await session.executeSingleCommandForTesting(relMove)
            XCTFail("Expected synthetic mode (postEvents == false) to fall back to stale Display 1 lastPointerScreenPoint")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .pointerOutsideActiveDisplay)
        }
    }
}
