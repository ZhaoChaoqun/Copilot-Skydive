import AppKit
import CoreGraphics
import XCTest
@testable import CopilotSkydive

private final class LockedPointsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _points: [CGPoint] = []
    var points: [CGPoint] { lock.withLock { _points } }
    func append(_ point: CGPoint) { lock.withLock { _points.append(point) } }
}

private final class CursorTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _enableCount = 0
    private var _hideCount = 0
    private var _showCount = 0
    private var _events: [String] = []
    private let enableResult: Bool

    init(enableResult: Bool = true) {
        self.enableResult = enableResult
    }

    var enableCount: Int { lock.withLock { _enableCount } }
    var hideCount: Int { lock.withLock { _hideCount } }
    var showCount: Int { lock.withLock { _showCount } }
    var events: [String] { lock.withLock { _events } }

    func makeOperations() -> SystemCursorVisibilityGuard.Operations {
        SystemCursorVisibilityGuard.Operations(
            enableBackgroundCursor: { [self] in
                lock.withLock {
                    _enableCount += 1
                    _events.append("enable")
                }
                return enableResult
            },
            hideCursor: { [self] in
                lock.withLock {
                    _hideCount += 1
                    _events.append("hide")
                }
            },
            showCursor: { [self] in
                lock.withLock {
                    _showCount += 1
                    _events.append("show")
                }
            }
        )
    }
}

private final class CursorTestMockTransport: RealtimeTransport, @unchecked Sendable {
    var rateLimitGate: ResponsesRateLimitGate { ResponsesRateLimitGate() }
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {}
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
    func reserveResponseGeneration() -> UInt64 { 1 }
    func setInstructions(_ instructions: String) async {}
    func syncPictureGeometry(width: Int, height: Int, displayPointsPerPixel: Double) async {}
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { false }
    func stopVoiceTranscription() async {}
    func appendAudioPCM16(_ pcm16Data: Data) async {}
    func commitAudioBuffer() async {}
    func clearAudioBuffer() async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool, responseGeneration: UInt64?) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
    func compactAfterCompletedTurn() async {}
    func resetConversation(rotateCacheKey: Bool) async {}
}

final class VirtualCursorDecouplingTests: XCTestCase {

    // MARK: - 1. SystemCursorVisibilityGuard Balanced Hide / Show & Idempotency

    func testSystemCursorVisibilityGuardBalancesRepeatedAcquiresAndReleasesAndForceShow() {
        let counter = CursorTestCounter(enableResult: true)
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())

        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertFalse(guardCoord.isHidden)

        // Repeated acquires only invoke OS hide + background-cursor setup once on 0 -> 1.
        XCTAssertEqual(guardCoord.acquireHidden(), 1)
        XCTAssertTrue(guardCoord.isHidden)
        XCTAssertTrue(guardCoord.isBackgroundCursorEnabled)
        XCTAssertEqual(counter.enableCount, 1)
        XCTAssertEqual(counter.hideCount, 1)
        XCTAssertEqual(counter.showCount, 0)

        XCTAssertEqual(guardCoord.acquireHidden(), 2)
        XCTAssertEqual(guardCoord.acquireHidden(), 3)
        XCTAssertEqual(guardCoord.hideDepth, 3)
        XCTAssertEqual(counter.enableCount, 1)
        XCTAssertEqual(counter.hideCount, 1, "OS hide must only fire on 0 -> 1 transition")
        XCTAssertEqual(counter.showCount, 0)

        // Partial releases decrement hideDepth without showing cursor early.
        XCTAssertEqual(guardCoord.releaseHidden(), 2)
        XCTAssertTrue(guardCoord.isHidden)
        XCTAssertEqual(counter.showCount, 0)

        XCTAssertEqual(guardCoord.releaseHidden(), 1)
        XCTAssertTrue(guardCoord.isHidden)
        XCTAssertEqual(counter.showCount, 0)

        // Final release 1 -> 0 shows hardware cursor once.
        XCTAssertEqual(guardCoord.releaseHidden(), 0)
        XCTAssertFalse(guardCoord.isHidden)
        XCTAssertEqual(counter.showCount, 1)

        // Extra release and forceShowAll on 0 are strictly idempotent no-ops.
        XCTAssertEqual(guardCoord.releaseHidden(), 0)
        guardCoord.forceShowAll()
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)

        // Re-acquiring multiple times then calling forceShowAll() collapses N -> 0 with one OS show
        // and does not re-call enableBackgroundCursor after initial configuration.
        XCTAssertEqual(guardCoord.acquireHidden(), 1)
        XCTAssertEqual(guardCoord.acquireHidden(), 2)
        XCTAssertEqual(counter.enableCount, 1)
        XCTAssertEqual(counter.hideCount, 2)

        guardCoord.forceShowAll()
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertFalse(guardCoord.isHidden)
        XCTAssertEqual(counter.showCount, 2)
        XCTAssertEqual(counter.events, ["enable", "hide", "show", "hide", "show"])

        // Second forceShowAll() stays idempotent.
        guardCoord.forceShowAll()
        XCTAssertEqual(counter.showCount, 2)
    }

    func testSystemCursorVisibilityGuardGracefullyFallsBackWhenBackgroundSPIUnavailable() {
        let counter = CursorTestCounter(enableResult: false)
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())

        XCTAssertEqual(guardCoord.acquireHidden(), 1)
        XCTAssertFalse(guardCoord.isBackgroundCursorEnabled)
        XCTAssertEqual(counter.enableCount, 1)
        XCTAssertEqual(counter.hideCount, 1, "Fallback must still execute CGDisplayHideCursor when background SPI is unavailable")

        XCTAssertEqual(guardCoord.releaseHidden(), 0)
        XCTAssertEqual(counter.showCount, 1)
    }

    func testHeadlessXCTestGuardNeverTouchesHostSystemCursor() {
        XCTAssertTrue(SystemCursorVisibilityGuard.isXCTestEnvironment)

        let counter = CursorTestCounter(enableResult: true)
        let guarded = SystemCursorVisibilityGuard(operations: counter.makeOperations(), respectXCTestGuard: true)

        XCTAssertEqual(guarded.acquireHidden(), 1)
        XCTAssertEqual(guarded.acquireHidden(), 2)
        XCTAssertTrue(guarded.isHidden)
        XCTAssertEqual(guarded.releaseHidden(), 1)
        guarded.forceShowAll()
        XCTAssertEqual(guarded.hideDepth, 0)

        XCTAssertEqual(counter.enableCount, 0, "XCTest guard must never invoke background-cursor SPI on host Mac")
        XCTAssertEqual(counter.hideCount, 0, "XCTest guard must never hide the host Mac's real cursor")
        XCTAssertEqual(counter.showCount, 0, "XCTest guard must never call CGDisplayShowCursor on host Mac")

        // Verify VirtualInput.restoreHardwareCursor records programmatic warp cleanly without moving host cursor.
        let monitor = PhysicalInputMonitor()
        let pt = CGPoint(x: 333, y: 444)
        VirtualInput.restoreHardwareCursor(to: pt, physicalMonitor: monitor)
        XCTAssertEqual(monitor.programmaticWarpCount, 1)
        XCTAssertEqual(monitor.lastProgrammaticWarpPoint, pt)
        XCTAssertTrue(monitor.isProgrammaticWarp(at: pt))
        XCTAssertFalse(monitor.isInterrupted())
    }

    // MARK: - 2. UserCursorAnchorPanel Placement & Normal Turn Restore

    @MainActor
    func testAnchorPinsAtPreTakeoverPointWhileAgentMovesAndNormalFinishWarpsBackMarkingProgrammaticWarp() {
        _ = NSApplication.shared
        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        let monitor = PhysicalInputMonitor()
        let userPreTakeover = CGPoint(x: 185, y: 275)
        var restoredWarps: [CGPoint] = []
        var warpObservedProgrammaticFlag: [Bool] = []

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            cursorLocationProvider: { userPreTakeover },
            warpHardwareCursor: { pt in
                // PhysicalInputMonitor MUST already have recorded this warp BEFORE hardware warp runs.
                warpObservedProgrammaticFlag.append(monitor.isProgrammaticWarp(at: pt))
                restoredWarps.append(pt)
            }
        )

        // Initially both panels hidden and system cursor visible.
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertNil(controller.savedUserCursorPoint)
        XCTAssertEqual(guardCoord.hideDepth, 0)

        // Verify UserCursorAnchorPanel non-activating, click-through, stationary, capture-policy invariants.
        let anchorPanel = controller.anchorPanelForTesting
        XCTAssertTrue(anchorPanel.ignoresMouseEvents)
        XCTAssertTrue(anchorPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(anchorPanel.styleMask.contains(.borderless))
        XCTAssertFalse(anchorPanel.canBecomeKey)
        XCTAssertFalse(anchorPanel.canBecomeMain)
        XCTAssertTrue(anchorPanel.collectionBehavior.contains(.stationary))
        XCTAssertEqual(anchorPanel.level, xctestHiddenOverlayWindowLevel)
        XCTAssertEqual(controller.anchorPanelFrameSize, CGSize(width: 28, height: 40))

        // First appearance: snapshot user cursor, pin anchor at userPreTakeover, hide hardware cursor.
        let target1 = CGPoint(x: 820, y: 460)
        state.agentCursorTarget = target1
        state.agentCursorVisible = true

        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.savedUserCursorPoint, userPreTakeover)
        XCTAssertEqual(guardCoord.hideDepth, 1)
        XCTAssertEqual(counter.hideCount, 1)
        XCTAssertEqual(counter.showCount, 0)

        let expectedAnchorOrigin = AgentCursorPanelController.anchorPanelOrigin(
            forAppKitTip: cgPointToAppKit(userPreTakeover)
        )
        XCTAssertEqual(controller.anchorPanelFrameOrigin.x, expectedAnchorOrigin.x, accuracy: 0.5)
        XCTAssertEqual(controller.anchorPanelFrameOrigin.y, expectedAnchorOrigin.y, accuracy: 0.5)
        XCTAssertEqual(controller.anchorPanelAlphaValue, 1.0, accuracy: 0.001)

        // Move virtual agent cursor across multiple coordinates (including secondary display coordinates);
        // anchor MUST remain pinned at userPreTakeover and hideDepth MUST stay at 1.
        let target2 = CGPoint(x: 2140, y: 540)
        state.agentCursorTarget = target2
        let expectedAgentOrigin2 = AgentCursorPanelController.panelOrigin(forAppKitTip: cgPointToAppKit(target2))
        XCTAssertEqual(controller.panelFrameOrigin.x, expectedAgentOrigin2.x, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrameOrigin.y, expectedAgentOrigin2.y, accuracy: 0.5)
        XCTAssertEqual(controller.anchorPanelFrameOrigin.x, expectedAnchorOrigin.x, accuracy: 0.5)
        XCTAssertEqual(controller.anchorPanelFrameOrigin.y, expectedAnchorOrigin.y, accuracy: 0.5)
        XCTAssertEqual(controller.savedUserCursorPoint, userPreTakeover)
        XCTAssertEqual(guardCoord.hideDepth, 1)
        XCTAssertEqual(counter.hideCount, 1)

        // Normal turn end (physicalTakeover == false): dismiss anchor, warp hardware cursor back to
        // savedUserCursorPoint (marking programmatic warp first), and show system cursor.
        state.agentCursorVisible = false

        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.anchorPanelAlphaValue, 0.0, accuracy: 0.001)
        XCTAssertNil(controller.savedUserCursorPoint)
        XCTAssertEqual(restoredWarps, [userPreTakeover])
        XCTAssertEqual(warpObservedProgrammaticFlag, [true])
        XCTAssertEqual(monitor.programmaticWarpCount, 1)
        XCTAssertEqual(monitor.lastProgrammaticWarpPoint, userPreTakeover)
        XCTAssertFalse(
            monitor.recordObservedMouseEvent(at: userPreTakeover, isMouseButtonDown: false, isSyntheticEvent: false),
            "OS mouseMoved notification at restore warp target must be ignored by PhysicalInputMonitor"
        )
        XCTAssertFalse(monitor.isInterrupted())
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)
    }

    // MARK: - 3. Physical User Takeover (No Snap-Back)

    @MainActor
    func testPhysicalMouseTakeoverDismissesBothOverlaysShowsCursorAtCurrentLocationWithoutWarpBack() {
        _ = NSApplication.shared
        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        let monitor = PhysicalInputMonitor()
        let userPreTakeover = CGPoint(x: 120, y: 200)
        var restoredWarps: [CGPoint] = []
        var takeoverCallbackCount = 0

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            cursorLocationProvider: { userPreTakeover },
            warpHardwareCursor: { pt in restoredWarps.append(pt) },
            onPhysicalTakeover: { takeoverCallbackCount += 1 }
        )

        state.agentCursorTarget = CGPoint(x: 900, y: 500)
        state.agentCursorVisible = true
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        // Agent programmatic warp to (900, 500) is NOT treated as user takeover.
        let now = CFAbsoluteTimeGetCurrent()
        monitor.recordProgrammaticWarp(to: CGPoint(x: 900, y: 500), timestamp: now)
        XCTAssertFalse(monitor.recordObservedMouseEvent(at: CGPoint(x: 902, y: 501), timestamp: now + 0.02, isSyntheticEvent: false))
        XCTAssertFalse(monitor.recordObservedMouseEvent(at: CGPoint(x: 300, y: 300), timestamp: now + 0.02, isSyntheticEvent: true))
        XCTAssertFalse(monitor.isInterrupted())

        // Genuine physical user mouse movement far away from programmatic warp triggers takeover.
        let userNewPhysicalPoint = CGPoint(x: 640, y: 350)
        XCTAssertTrue(monitor.recordObservedMouseEvent(at: userNewPhysicalPoint, timestamp: now + 0.05, isSyntheticEvent: false))
        XCTAssertTrue(monitor.isInterrupted())
        XCTAssertTrue(monitor.isPhysicalTakeover)

        controller.handlePhysicalTakeover()

        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertNil(controller.savedUserCursorPoint)
        XCTAssertTrue(restoredWarps.isEmpty, "Physical user takeover must NEVER warp hardware cursor back to savedUserCursorPoint")
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)
        XCTAssertEqual(takeoverCallbackCount, 1)

        // Repeated physical takeover call is strictly idempotent.
        controller.handlePhysicalTakeover()
        XCTAssertEqual(counter.showCount, 1)
        XCTAssertEqual(takeoverCallbackCount, 1)
    }

    @MainActor
    func testKeyboardOrDoubleEscapeTakeoverDismissesWithoutWarpBack() {
        _ = NSApplication.shared
        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        let monitor = PhysicalInputMonitor()
        var restoredWarps: [CGPoint] = []

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            cursorLocationProvider: { CGPoint(x: 210, y: 310) },
            warpHardwareCursor: { pt in restoredWarps.append(pt) }
        )

        state.agentCursorVisible = true
        XCTAssertEqual(guardCoord.hideDepth, 1)
        XCTAssertTrue(controller.isAnchorPanelVisible)

        // Double-Esc marks physical takeover on monitor; hiding via state must NOT warp back.
        XCTAssertFalse(monitor.escapeDetector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 50.0))
        XCTAssertTrue(monitor.escapeDetector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 50.15))
        XCTAssertTrue(monitor.isPhysicalTakeover)

        state.agentCursorVisible = false

        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertTrue(restoredWarps.isEmpty, "Double-Escape takeover must not snap cursor back to savedUserCursorPoint")
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)
    }

    // MARK: - 4. Deinit & Termination Cleanup Guarantee

    @MainActor
    func testAgentCursorControllerDeinitAndTerminationCleanupAlwaysRestoreSystemCursor() {
        _ = NSApplication.shared
        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())

        do {
            let controller = AgentCursorPanelController(
                state: state,
                visibilityGuard: guardCoord,
                physicalMonitor: PhysicalInputMonitor(),
                cursorLocationProvider: { CGPoint(x: 100, y: 100) },
                warpHardwareCursor: { _ in }
            )
            state.agentCursorVisible = true
            XCTAssertTrue(controller.isPanelVisible)
            XCTAssertEqual(guardCoord.hideDepth, 1)
            XCTAssertEqual(counter.hideCount, 1)
            XCTAssertEqual(counter.showCount, 0)
        }

        // Controller deallocated while cursor was visible: deinit MUST release hideDepth to 0.
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)

        // Termination cleanup also collapses any nested depth safely.
        state.agentCursorVisible = false
        let controller2 = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: PhysicalInputMonitor(),
            cursorLocationProvider: { CGPoint(x: 100, y: 100) },
            warpHardwareCursor: { _ in }
        )
        state.agentCursorVisible = true
        XCTAssertEqual(guardCoord.hideDepth, 1)
        controller2.forceCleanupForTermination()
        XCTAssertFalse(controller2.isPanelVisible)
        XCTAssertFalse(controller2.isAnchorPanelVisible)
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 2)
    }

    // MARK: - 5. End-to-End DesktopSession Integration (Pre-Warp Snapshot, Stop Restore, Interrupt Takeover)

    @MainActor
    func testDesktopSessionMoveSnapshotsUserCursorBeforeWarpAndRestoresOnStopOrSkipsWarpOnPhysicalTakeover() async throws {
        _ = NSApplication.shared
        PhysicalInputMonitor.shared.reset(clearWarpHistory: true)
        defer { PhysicalInputMonitor.shared.reset(clearWarpHistory: true) }

        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        let userCursorOrigin = CGPoint(x: 160, y: 240)
        var restoredWarps: [CGPoint] = []

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: .shared,
            cursorLocationProvider: { CGPoint(x: 999, y: 999) },
            warpHardwareCursor: { pt in restoredWarps.append(pt) }
        )

        let session = DesktopSession(
            state: state,
            realtime: CursorTestMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: .live
        )
        session.liveCursorProvider = { userCursorOrigin }

        let bounds = DesktopCommandSyntax.PictureBounds(width: 1512, height: 982)
        let moveCmd = try DesktopCommandSyntax.parseCommandLine("move 740,420", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(moveCmd)

        // Pre-takeover snapshot captured userCursorOrigin BEFORE move target; anchor stays pinned there.
        XCTAssertTrue(state.agentCursorVisible)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.savedUserCursorPoint, userCursorOrigin)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        // Second move must NOT overwrite savedUserCursorPoint.
        let moveCmd2 = try DesktopCommandSyntax.parseCommandLine("move 1020,610", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(moveCmd2)
        XCTAssertEqual(controller.savedUserCursorPoint, userCursorOrigin)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        // Normal `stop` command restores hardware cursor back to userCursorOrigin and shows system cursor.
        let stopCmd = try DesktopCommandSyntax.parseCommandLine("stop", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(stopCmd)
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertEqual(restoredWarps, [userCursorOrigin])
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)

        // Turn 2: start move, then interrupt with physical takeover -> NO snap-back warp.
        restoredWarps.removeAll()
        let userCursorTurn2 = CGPoint(x: 320, y: 410)
        session.liveCursorProvider = { userCursorTurn2 }
        _ = try await session.executeCommandForTesting(moveCmd)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.savedUserCursorPoint, userCursorTurn2)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        session.interrupt(playCue: false, physicalTakeover: true)
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertTrue(restoredWarps.isEmpty, "Physical takeover interrupt must not warp back to savedUserCursorPoint")
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 2)

        // Turn 3: first command is `click left` (not `move`) — must still snapshot user cursor BEFORE
        // click execution and restore cleanly on `hangup`.
        restoredWarps.removeAll()
        let userCursorTurn3 = CGPoint(x: 420, y: 510)
        session.liveCursorProvider = { userCursorTurn3 }
        let clickCmd = try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(clickCmd)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.savedUserCursorPoint, userCursorTurn3)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        let hangupCmd = try DesktopCommandSyntax.parseCommandLine("hangup", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(hangupCmd)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertEqual(restoredWarps, [userCursorTurn3])
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 3)

        // Turn 4: first command is mouse `hold left` — snapshots pre-takeover cursor, then releases & restores on `stop`.
        restoredWarps.removeAll()
        let userCursorTurn4 = CGPoint(x: 515, y: 605)
        session.liveCursorProvider = { userCursorTurn4 }
        let holdCmd = try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds)
        _ = try await session.executeCommandForTesting(holdCmd)
        XCTAssertTrue(controller.isAnchorPanelVisible)
        XCTAssertEqual(controller.savedUserCursorPoint, userCursorTurn4)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        _ = try await session.executeCommandForTesting(stopCmd)
        XCTAssertEqual(restoredWarps, [userCursorTurn4])
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 4)
    }

    @MainActor
    func testPhysicalInputMonitorDistinguishesSyntheticAndJitterFromPhysicalClickAndArrowTipIsExactZeroZero() {
        let monitor = PhysicalInputMonitor()
        let t0: CFAbsoluteTime = 1000.0
        monitor.setBaselineCursorPoint(CGPoint(x: 200, y: 200))

        // Micro-jitter (< 12pt) around baseline is ignored.
        XCTAssertFalse(monitor.recordObservedMouseEvent(at: CGPoint(x: 205, y: 204), timestamp: t0 + 0.5))
        XCTAssertFalse(monitor.isInterrupted())

        // Synthetic click from VirtualInput is ignored.
        XCTAssertFalse(monitor.recordObservedMouseEvent(at: CGPoint(x: 800, y: 600), isMouseButtonDown: true, timestamp: t0 + 0.5, isSyntheticEvent: true))
        XCTAssertFalse(monitor.isInterrupted())

        // Real physical mouse click immediately triggers takeover even at baseline.
        XCTAssertTrue(monitor.recordObservedMouseEvent(at: CGPoint(x: 200, y: 200), isMouseButtonDown: true, timestamp: t0 + 0.6, isSyntheticEvent: false))
        XCTAssertTrue(monitor.isInterrupted())
        XCTAssertTrue(monitor.isPhysicalTakeover)

        // Reset clears conflict while preserving recent warp protection if requested.
        monitor.recordProgrammaticWarp(to: CGPoint(x: 300, y: 300), timestamp: t0 + 1.0)
        monitor.reset()
        XCTAssertFalse(monitor.isInterrupted())
        XCTAssertTrue(monitor.isProgrammaticWarp(at: CGPoint(x: 300, y: 300), timestamp: t0 + 1.05))

        // StandardMacCursorArrowShape starts with exact (0, 0) tip hotspot.
        let path = StandardMacCursorArrowShape().path(in: CGRect(x: 0, y: 0, width: 15, height: 22))
        XCTAssertEqual(path.boundingRect.minX, 0.0, accuracy: 0.001)
        XCTAssertEqual(path.boundingRect.minY, 0.0, accuracy: 0.001)

        // Non-@Published cursor decoupling state on AppState emits zero objectWillChange fanout.
        let state = AppState()
        var broadcasts = 0
        let cancellable = state.objectWillChange.sink { _ in broadcasts += 1 }
        defer { cancellable.cancel() }
        state.savedUserCursorPoint = CGPoint(x: 123, y: 456)
        state.agentCursorDismissPhysicalTakeover = true
        XCTAssertEqual(broadcasts, 0)
    }

    // MARK: - 6. Round-1 Review Fixes: Stale Takeover Guard, Multi-Frame Delta Accumulation, Wake/Display Safety

    @MainActor
    func testStaleOnWillStartPointerActivityAfterPhysicalTakeoverOrTurnEndNeverReHidesCursor() async throws {
        _ = NSApplication.shared
        PhysicalInputMonitor.shared.reset(clearWarpHistory: true)
        defer { PhysicalInputMonitor.shared.reset(clearWarpHistory: true) }

        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: .shared,
            cursorLocationProvider: { CGPoint(x: 150, y: 250) },
            warpHardwareCursor: { _ in }
        )
        let session = DesktopSession(
            state: state,
            realtime: CursorTestMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: .live
        )

        // 1. No active turn (turn already ended): stale onWillStartPointerActivity must NOT show/hide cursor.
        await session.commandExecutor.delegates.onWillStartPointerActivity?(CGPoint(x: 150, y: 250))
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.hideCount, 0)

        // 2. Physical takeover occurring DURING onWillStartPointerActivity MainActor hop aborts CommandExecutor
        //    before ANY move/click/hold step or hardware warp can fire.
        let isolatedMonitor = PhysicalInputMonitor()
        let emittedWaypoints = LockedPointsBox()
        var delegates = CommandExecutor.Delegates()
        delegates.onWillStartPointerActivity = { _ in
            isolatedMonitor.recordPhysicalConflict("User moved physical mouse mid-hop")
        }
        delegates.onCursorMoved = { pt in
            emittedWaypoints.append(pt)
        }
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: isolatedMonitor,
            delegates: delegates
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1512, height: 982)
        let moveCmd = try DesktopCommandSyntax.parseCommandLine("move 700,400", pictureBounds: bounds)
        do {
            _ = try await executor.execute(moveCmd)
            XCTFail("Expected userInputConflict when physical takeover triggers during onWillStartPointerActivity")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        }
        XCTAssertTrue(emittedWaypoints.points.isEmpty, "No move waypoints may fire after takeover during onWillStartPointerActivity")

        // Same guard for click and mouse hold.
        isolatedMonitor.reset(clearWarpHistory: true)
        let clickCmd = try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        do {
            _ = try await executor.execute(clickCmd)
            XCTFail("Expected userInputConflict on click after takeover during onWillStartPointerActivity")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        }
        XCTAssertTrue(emittedWaypoints.points.isEmpty)

        isolatedMonitor.reset(clearWarpHistory: true)
        let holdCmd = try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds)
        do {
            _ = try await executor.execute(holdCmd)
            XCTFail("Expected userInputConflict on mouse hold after takeover during onWillStartPointerActivity")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else {
                XCTFail("Expected .userInputConflict, got \(err)")
            }
        }
        XCTAssertTrue(executor.state.heldButtons.isEmpty)

        // 3. Even if PhysicalInputMonitor.shared is interrupted while a turn is active, DesktopSession's
        //    onWillStartPointerActivity must refuse to re-hide the cursor.
        PhysicalInputMonitor.shared.recordPhysicalConflict("User took over")
        await session.commandExecutor.delegates.onWillStartPointerActivity?(CGPoint(x: 300, y: 300))
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.hideCount, 0)
    }

    func testMultiFrameSmallPhysicalDeltasInterleavedWithProgrammaticWarpsTriggerTakeover() {
        let monitor = PhysicalInputMonitor()
        var t: CFAbsoluteTime = 2000.0

        // Simulate interpolated 8ms agent warps interleaved with 4pt physical mouse movement per frame
        // (~500pt/s). recordProgrammaticWarp must NEVER reset accumulatedPhysicalMovePoints.
        for frame in 1...4 {
            let agentX = CGFloat(500 + frame * 15)
            let agentPt = CGPoint(x: agentX, y: 400)
            monitor.recordProgrammaticWarp(to: agentPt, timestamp: t)

            // Zero-delta OS echo right on agentPt is ignored and does not accumulate physical travel.
            XCTAssertFalse(
                monitor.recordObservedMouseEvent(
                    at: agentPt,
                    timestamp: t + 0.001,
                    isSyntheticEvent: false,
                    deltaX: 0,
                    deltaY: 0
                )
            )
            // Synthetic event with arbitrary delta is also ignored.
            XCTAssertFalse(
                monitor.recordObservedMouseEvent(
                    at: CGPoint(x: agentX + 50, y: 400),
                    timestamp: t + 0.002,
                    isSyntheticEvent: true,
                    deltaX: 50,
                    deltaY: 0
                )
            )

            // Real 4pt physical user mouse move near agentPt.
            let triggered = monitor.recordObservedMouseEvent(
                at: CGPoint(x: agentX + 4, y: 400),
                timestamp: t + 0.004,
                isSyntheticEvent: false,
                deltaX: 4,
                deltaY: 0
            )
            if frame < 4 {
                XCTAssertFalse(triggered, "Frame \(frame) cumulative \(frame * 4)pt < 16pt sliding-window deadband")
                XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, CGFloat(frame * 4), accuracy: 0.01)
                XCTAssertFalse(monitor.isInterrupted())
            } else {
                XCTAssertTrue(triggered, "Frame \(frame) cumulative \(frame * 4)pt >= 16pt must trigger physical yield")
                XCTAssertTrue(monitor.isInterrupted())
                XCTAssertTrue(monitor.isPhysicalTakeover)
                break
            }
            t += 0.008
        }

        // Only PhysicalInputMonitor.reset() clears accumulatedPhysicalMovePoints.
        monitor.reset()
        XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, 0.0, accuracy: 0.001)
        XCTAssertFalse(monitor.isInterrupted())
    }

    @MainActor
    func testWakeAndDisconnectedDisplaySafelyReleaseHiddenSystemCursorWithoutWarpBack() {
        _ = NSApplication.shared
        let state = AppState()
        let counter = CursorTestCounter()
        let guardCoord = SystemCursorVisibilityGuard(operations: counter.makeOperations())
        var restoredWarps: [CGPoint] = []

        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: PhysicalInputMonitor(),
            cursorLocationProvider: { CGPoint(x: 99_999, y: 99_999) },
            warpHardwareCursor: { pt in restoredWarps.append(pt) }
        )

        // 1. System wake releases hidden cursor without warping back.
        state.agentCursorVisible = true
        XCTAssertEqual(guardCoord.hideDepth, 1)
        controller.handleDidWakeNotification()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 1)
        XCTAssertTrue(restoredWarps.isEmpty)

        // 2. Display topology change when anchor display is no longer online safely releases hidden cursor.
        state.agentCursorVisible = true
        XCTAssertEqual(guardCoord.hideDepth, 1)
        controller.handleScreenParametersDidChange()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isAnchorPanelVisible)
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertEqual(counter.showCount, 2)
        XCTAssertTrue(restoredWarps.isEmpty)
    }
}
