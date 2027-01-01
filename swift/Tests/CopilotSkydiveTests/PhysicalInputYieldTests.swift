import AppKit
import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class PhysicalInputYieldTests: XCTestCase {

    // MARK: - Helpers

    private func makeFrame(capturedAtMonotonic: CFAbsoluteTime) -> CapturedFrame {
        let base = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: base.cgImage,
            jpegData: base.jpegData,
            geometry: base.geometry,
            thumbnail: base.thumbnail,
            capturedAt: CFAbsoluteTimeGetCurrent(),
            capturedAtMonotonic: capturedAtMonotonic,
            frameGeneration: base.frameGeneration,
            activeWindowID: base.activeWindowID,
            activeAppPID: base.activeAppPID,
            windowFrame: base.windowFrame,
            backdropCGImage: base.backdropCGImage
        )
    }

    private func makeHotKeyManager(
        monitor: PhysicalInputMonitor,
        onTrigger: @escaping @MainActor (UInt32) -> Void = { _ in }
    ) -> GlobalHotKeyManager {
        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskControl, .maskAlternate],
                    label: "⌃⌥Space"
                ),
                GlobalHotKeyMatcher.Binding(
                    id: 2,
                    keyCode: UInt32(kVK_ANSI_K),
                    modifiers: [.maskAlternate],
                    label: "⌥K"
                )
            ],
            hotKeySignature: 0x50594C44, // 'PYLD'
            physicalMonitor: monitor,
            onTrigger: onTrigger
        )
        manager.start()
        return manager
    }

    // MARK: - 1. Synthetic Events (Scroll, Unicode Chunk, 25ms Key Burst) Trigger Zero False Yields

    @MainActor
    func testSyntheticScrollUnicodeAndRapidKeyBurstTriggerZeroFalseYieldsThroughEventTap() throws {
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        monitor.setObservationActive(true)
        let yieldCount = SharedLockedBox(0)
        monitor.setOnPhysicalYield { _ in yieldCount.mutate { $0 += 1 } }

        let manager = makeHotKeyManager(monitor: monitor)
        defer { manager.stop() }

        var t: CFAbsoluteTime = 500.0

        // 1a. Synthetic scroll events (VirtualInput.makeScrollEvent)
        for _ in 0..<10 {
            let scrollEv = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: -120, dx: 20))
            XCTAssertFalse(manager.handleTapCGEvent(type: .scrollWheel, event: scrollEv, timestampMonotonic: t))
            t += 0.025
        }

        // 1b. Synthetic unicode chunk events (VirtualInput.makeUnicodeChunkEvents)
        let units = Array("Hello Skydive 你好世界".utf16)
        for chunk in DesktopText.chunkUTF16(String(decoding: units, as: UTF16.self), maxUnitsPerChunk: 2) {
            let pair = try XCTUnwrap(VirtualInput.makeUnicodeChunkEvents(chunk))
            XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: pair.down, timestampMonotonic: t))
            t += 0.008
        }

        // 1c. Synthetic rapid 25ms arrow-key burst using the PRODUCTION `VirtualInput.makeKeyEvent` factory
        //     (never manual test tagging) simulating 2048 rapid press stream.
        let arrowCodes: [CGKeyCode] = [123, 125, 124, 126]
        for i in 0..<24 {
            let keyEv = try XCTUnwrap(VirtualInput.makeKeyEvent(keyCode: arrowCodes[i % arrowCodes.count], down: true))
            XCTAssertEqual(
                keyEv.getIntegerValueField(.eventSourceUserData),
                VirtualInput.syntheticEventUserData,
                "Production VirtualInput.makeKeyEvent must stamp syntheticEventUserData"
            )
            XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: keyEv, timestampMonotonic: t))
            t += 0.025
        }

        XCTAssertEqual(yieldCount.value, 0, "Synthetic scroll, unicode, and 25ms key bursts must trigger 0 false yields")
        XCTAssertNil(monitor.activeYieldFence)
        XCTAssertFalse(monitor.isInterrupted())

        // Negative control: one raw non-synthetic scroll wheel event MUST trigger `.click` yield immediately.
        let rawScroll = try XCTUnwrap(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -48, wheel2: 0, wheel3: 0)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .scrollWheel, event: rawScroll, timestampMonotonic: t + 0.05))
        XCTAssertEqual(yieldCount.value, 1)
        XCTAssertEqual(monitor.activeYieldFence?.scope, .click)
    }

    // MARK: - 2. 300ms Sliding Window Desk-Vibration Immunity vs Intentional 18pt Pointer Move

    func testSlidingWindowIgnoresSpacedDeskVibrationsAndTriggersOn18ptWithin300ms() {
        let monitor = PhysicalInputMonitor(quietPeriods: .default)
        let yieldScopes = SharedLockedBox<[PhysicalInputScope]>([])
        monitor.setOnPhysicalYield { fence in yieldScopes.mutate { $0.append(fence.scope) } }

        // 10 x 3pt desk vibrations spaced 2.0s apart = 30pt total, but every sample expires after 300ms -> 0 yields!
        var t: CFAbsoluteTime = 100.0
        for i in 0..<10 {
            let triggered = monitor.recordObservedMouseEvent(
                at: CGPoint(x: 500 + CGFloat(i) * 3, y: 400),
                isMouseButtonDown: false,
                timestamp: t,
                isSyntheticEvent: false,
                deltaX: 3.0,
                deltaY: 0.0
            )
            XCTAssertFalse(triggered, "Desk vibration #\(i + 1) (3pt spaced 2s apart) must NOT trigger yield")
            XCTAssertNil(monitor.activeYieldFence)
            t += 2.0
        }
        XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, 3.0, accuracy: 0.01)
        XCTAssertTrue(yieldScopes.value.isEmpty)

        // Intentional pointer movement: 6 x 3pt = 18pt within 200ms (<= 300ms sliding window) -> triggers `.pointer` yield!
        let burstStart: CFAbsoluteTime = 200.0
        var didTrigger = false
        for step in 0..<6 {
            let stepTime = burstStart + Double(step) * 0.04 // 0ms, 40ms, 80ms, 120ms, 160ms, 200ms
            let triggered = monitor.recordObservedMouseEvent(
                at: CGPoint(x: 600 + CGFloat(step + 1) * 3, y: 400),
                isMouseButtonDown: false,
                timestamp: stepTime,
                isSyntheticEvent: false,
                deltaX: 3.0,
                deltaY: 0.0
            )
            if step < 5 {
                // 3, 6, 9, 12, 15 < 16pt
                XCTAssertFalse(triggered)
            } else {
                // 18pt >= 16pt within 200ms
                didTrigger = triggered
            }
        }
        XCTAssertTrue(didTrigger, "18pt cumulative move within 300ms must trigger .pointer yield")
        XCTAssertEqual(monitor.activeYieldFence?.scope, .pointer)
        XCTAssertEqual(monitor.activeYieldFence?.revision, 1)
        XCTAssertEqual(monitor.activeYieldFence?.pictureRequiredAfter ?? -1, burstStart + 0.20, accuracy: 0.001)
        XCTAssertEqual(monitor.activeYieldFence?.resumeAfterMonotonic ?? -1, burstStart + 0.50, accuracy: 0.001)
        XCTAssertEqual(yieldScopes.value, [.pointer])
    }

    // MARK: - 3. Scope Isolation: Pointer Blocks Click/Drag Without Killing Press Stream; Click/Scroll Blocks All & Releases Held Inputs

    func testScopeIsolationInCommandExecutorAndHeldInputRelease() async throws {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        var delegates = CommandExecutor.Delegates()
        delegates.checkSecureInput = { false }
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            ),
            physicalMonitor: monitor,
            periodGuard: PeriodSubstitutionGuard(readEnabled: { false }, writeEnabled: { _ in }),
            delegates: delegates
        )
        executor.updatePictureTimestamp(100.0)

        // Trigger `.pointer` yield at t = 100.5 (newer than picture 100.0).
        XCTAssertTrue(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 800, y: 500),
                timestamp: 100.5,
                deltaX: 20.0,
                deltaY: 0.0
            )
        )
        XCTAssertEqual(monitor.activeYieldFence?.scope, .pointer)

        // 3a. Pure keyboard stream (`press left`, `press down`, `press right`) MUST continue uninterrupted under `.pointer`!
        for key in ["left", "down", "right"] {
            let pressCmd = try DesktopCommandSyntax.parseCommandLine("press \(key)", pictureBounds: bounds)
            let result = try await executor.execute(pressCmd)
            XCTAssertTrue(result.summary.contains("Pressed \(key)"))
        }

        // 3b. `click` and `hold left` (drag start) MUST be blocked under `.pointer`!
        let clickCmd = try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds)
        do {
            _ = try await executor.execute(clickCmd)
            XCTFail("Expected .pointer yield to block click")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else { XCTFail("Unexpected error: \(err)") }
        }

        let dragStartCmd = try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds)
        do {
            _ = try await executor.execute(dragStartCmd)
            XCTFail("Expected .pointer yield to block hold left (drag start)")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else { XCTFail("Unexpected error: \(err)") }
        }

        // 3c. Clear fence with fresh picture, hold a key + modifier + mouse button, then trigger `.click`/scroll yield:
        //     ALL external commands must be blocked AND held inputs must be released atomically (keys -> mouse -> modifiers)!
        XCTAssertNotNil(monitor.satisfyFenceIfFresh(pictureTime: 101.0, now: 101.0))
        executor.updatePictureTimestamp(101.0)
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold shift", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold a", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds))
        XCTAssertTrue(executor.state.hasHeldKeysOrModifiers)
        XCTAssertTrue(executor.state.hasHeldButtons)

        // Physical scroll triggers `.click` scope at t = 101.5.
        XCTAssertTrue(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 900, y: 500),
                isScroll: true,
                timestamp: 101.5,
                deltaY: -60.0
            )
        )
        XCTAssertEqual(monitor.activeYieldFence?.scope, .click)

        // Attempting ANY external command (`press`, `move`, `scroll`) rejects AND releases all held inputs!
        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("press up", pictureBounds: bounds))
            XCTFail("Expected .click/scroll yield to block press")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else { XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertFalse(executor.state.hasAnyHeldInput, "Conflicting .click/scroll yield must atomically release all held keys, mouse buttons, and modifiers")

        // `release` command is NEVER blocked even while `.click` fence is active.
        let releaseRes = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("release", pictureBounds: bounds))
        XCTAssertTrue(releaseRes.summary.contains("Released"))
    }

    @MainActor
    func testDesktopSessionPointerYieldDoesNotInterruptPureKeyboardStream() async throws {
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let executedKeys = SharedLockedBox<[String]>([])
        let frameClock = SharedLockedBox<CFAbsoluteTime>(1000.0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            let ts = frameClock.value
            frameClock.mutate { $0 += 1.0 }
            return self.makeFrame(capturedAtMonotonic: ts)
        }
        env.pressKeysAction = { key, _ in
            executedKeys.mutate { $0.append(key) }
            if key == "left" {
                // Physical mouse movement (22pt within 50ms -> `.pointer` scope) mid-2048 keyboard burst!
                _ = monitor.recordObservedMouseEvent(
                    at: CGPoint(x: 700, y: 400),
                    timestamp: 1000.2,
                    deltaX: 22.0,
                    deltaY: 0.0
                )
            }
            return true
        }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { 1000.5 }

        session.submitTextPrompt("Play 2048 moves")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press left\npress down\npress right\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let finished = await waitUntil { state.phase == .idle && executedKeys.value.count == 3 }
        XCTAssertTrue(finished, "Pure keyboard stream must complete all 3 presses despite .pointer mouse move")
        XCTAssertEqual(executedKeys.value, ["left", "down", "right"])
        XCTAssertFalse(state.agentCursorVisible)
        let textsCount = await transport.userTexts.count
        XCTAssertEqual(textsCount, 1, "Non-conflicting .pointer move must NOT inject a NACK continuation")
    }

    // MARK: - 4. Pure-Keyboard Turn (No AgentCursor Shown) Yields Immediately on Physical Key / Click

    @MainActor
    func testPureKeyboardTurnWithoutAgentCursorYieldsOnPhysicalKeyAndPreservesVoiceListeningAndTaskContext() async throws {
        let state = AppState()
        state.isVoiceActive = true
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let manager = makeHotKeyManager(monitor: monitor)
        defer { manager.stop() }

        let executedKeys = SharedLockedBox<[String]>([])
        let captureIndex = SharedLockedBox(0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            var idx = 0
            captureIndex.mutate {
                idx = $0
                $0 += 1
            }
            // Initial frame at t = 2000.0; post-yield fresh frame at t = 2001.0 (> 2000.5 physical key time).
            return self.makeFrame(capturedAtMonotonic: idx == 0 ? 2000.0 : 2001.0)
        }
        env.pressKeysAction = { key, _ in
            executedKeys.mutate { $0.append(key) }
            if key == "left" {
                // Inject a real non-synthetic physical keyDown + keyUp (`a`) through GlobalHotKeyManager's tap router
                // while AgentCursor has NEVER been shown (`state.agentCursorVisible == false`).
                if let physicalKeyDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true) {
                    _ = manager.handleTapCGEvent(type: .keyDown, event: physicalKeyDown, timestampMonotonic: 2000.5)
                }
                if let physicalKeyUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: false) {
                    _ = manager.handleTapCGEvent(type: .keyUp, event: physicalKeyUp, timestampMonotonic: 2000.55)
                }
            }
            return true
        }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { 2001.0 }
        session.physicalYieldSleepOverride = { _ in }

        session.submitTextPrompt("Keep sliding tiles")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)
        XCTAssertTrue(monitor.isObservationActive, "Observation must be active during pure-keyboard turn even without AgentCursor")
        XCTAssertFalse(state.agentCursorVisible)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press left\npress down\npress right\npress up\n"))

        let nackSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(nackSent, "Yielding pure-keyboard turn must deliver a fresh-observation NACK continuation")

        // Only the first key ran before yield; queued tail (`down`, `right`, `up`) was skipped cleanly!
        XCTAssertEqual(executedKeys.value, ["left"])
        XCTAssertFalse(state.agentCursorVisible)
        XCTAssertTrue(state.isVoiceActive, "Voice Listening must stay active across physical yield")

        let nackPrompt = await transport.userTexts[1].text
        XCTAssertTrue(
            nackPrompt.contains("[User input interruption] NACK user-input scope=keyboard"),
            "Continuation must include scoped Tier-2 NACK header: \(nackPrompt)"
        )
        XCTAssertTrue(
            nackPrompt.contains("[EffectLedger]"),
            "Continuation must include EffectLedger accounting: \(nackPrompt)"
        )
        XCTAssertTrue(
            nackPrompt.contains("press left -> succeeded"),
            "EffectLedger must record confirmed executed press left: \(nackPrompt)"
        )
        XCTAssertEqual(
            nackPrompt.components(separatedBy: "-> skipped").count - 1,
            3,
            "EffectLedger must record all 3 skipped tail commands as skipped: \(nackPrompt)"
        )
        XCTAssertTrue(
            nackPrompt.contains("Active goal (context only): \"Keep sliding tiles\""),
            "Task context must be preserved (not wiped by interruptInternal): \(nackPrompt)"
        )
    }

    // MARK: - 5. Fresh-Picture Epoch Fence (`pictureTime > pictureRequiredAfter` Strict Even at 0ms)

    @MainActor
    func testFreshPictureEpochFenceRejectsStaleScreenshotsStrictlyAtZeroQuietPeriodAndClearsOnFreshFrame() async throws {
        // 5a. Pure unit proof at 0ms quiet period: `<= pictureRequiredAfter` rejected, `> pictureRequiredAfter` accepted.
        let unitMonitor = PhysicalInputMonitor(quietPeriods: .zero)
        XCTAssertTrue(
            unitMonitor.recordObservedMouseEvent(
                at: CGPoint(x: 400, y: 300),
                isMouseButtonDown: true,
                timestamp: 300.0
            )
        )
        let fence = try XCTUnwrap(unitMonitor.activeYieldFence)
        XCTAssertEqual(fence.pictureRequiredAfter, 300.0)
        XCTAssertEqual(fence.resumeAfterMonotonic, 300.0)

        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)
        XCTAssertNotNil(unitMonitor.activeConflict(for: clickCmd, pictureTime: 299.9, now: 305.0))
        XCTAssertNotNil(unitMonitor.activeConflict(for: clickCmd, pictureTime: 300.0, now: 305.0), "Exact equality pictureTime == pictureRequiredAfter must still be rejected")
        XCTAssertNil(unitMonitor.satisfyFenceIfFresh(pictureTime: 299.9, now: 305.0))
        XCTAssertNil(unitMonitor.satisfyFenceIfFresh(pictureTime: 300.0, now: 305.0))
        XCTAssertNotNil(unitMonitor.activeYieldFence)

        let cleared = unitMonitor.satisfyFenceIfFresh(pictureTime: 300.001, now: 305.0)
        XCTAssertEqual(cleared?.scope, .click)
        XCTAssertNil(unitMonitor.activeYieldFence)
        XCTAssertNil(unitMonitor.activeConflict(for: clickCmd, pictureTime: 300.001, now: 305.0))

        // 5b. EnvConfig defaults (300/500/600 ms) and explicit 0ms env overrides.
        let isolatedDefaultsSuite = "com.copilot.skydive.test.quiet.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: isolatedDefaultsSuite))
        defer { isolatedDefaults.removePersistentDomain(forName: isolatedDefaultsSuite) }

        let defaultPeriods = EnvConfig(values: [:]).resolvePhysicalInputQuietPeriods(userDefaults: isolatedDefaults)
        XCTAssertEqual(defaultPeriods, .init(pointerMs: 300, keyboardMs: 500, clickMs: 600))

        let zeroPeriods = EnvConfig(values: [
            "SKYDIVE_POINTER_QUIET_MS": "0",
            "SKYDIVE_KEYBOARD_QUIET_MS": "0",
            "SKYDIVE_CLICK_QUIET_MS": "0"
        ]).resolvePhysicalInputQuietPeriods(userDefaults: isolatedDefaults)
        XCTAssertEqual(zeroPeriods, .zero)

        // 5c. End-to-end DesktopSession: stale frames (`<= 500.5`) rejected; Blossom shows "You're in control";
        //     fresh frame (`500.8 > 500.5`) clears fence and delivers NACK + EffectLedger!
        let state = AppState()
        state.isVoiceActive = true
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let executedClicks = SharedLockedBox(0)
        let captureCalls = SharedLockedBox(0)
        let observedBlossomTitles = SharedLockedBox<[String]>([])
        let observedStatusTexts = SharedLockedBox<[String]>([])

        // Capture sequence:
        //   call 0 (initial user turn): 500.0
        //   call 1 (stale retry 1):     500.0  (<= 500.5 -> REJECTED)
        //   call 2 (stale retry 2):     500.5  (== 500.5 -> REJECTED)
        //   call 3 (fresh capture):     500.8  (> 500.5  -> ACCEPTED)
        let frameTimestamps: [CFAbsoluteTime] = [500.0, 500.0, 500.5, 500.8]

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            var idx = 0
            captureCalls.mutate {
                idx = $0
                $0 += 1
            }
            if idx == 1 {
                await MainActor.run {
                    observedBlossomTitles.mutate { $0.append(state.blossomStatus.taskTitle) }
                    observedStatusTexts.mutate { $0.append(state.statusText) }
                }
            }
            let ts = frameTimestamps[min(idx, frameTimestamps.count - 1)]
            return self.makeFrame(capturedAtMonotonic: ts)
        }
        env.clickAction = { _, _, _, _ in
            executedClicks.mutate { $0 += 1 }
        }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { 500.8 }
        session.physicalYieldSleepOverride = { _ in }

        session.submitTextPrompt("Click the submit button")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // User physically clicks at t = 500.5 BEFORE the model's stale-screenshot batch arrives.
        XCTAssertTrue(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 900, y: 450),
                isMouseButtonDown: true,
                timestamp: 500.5
            )
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click left\npress enter\n"))

        let nackSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(nackSent)

        XCTAssertEqual(executedClicks.value, 0, "Stale-screenshot click planned at t=500.0 <= 500.5 must NEVER execute")
        XCTAssertEqual(captureCalls.value, 4, "Initial capture + 2 rejected stale retries + 1 accepted fresh frame = 4")
        XCTAssertEqual(observedBlossomTitles.value.first, "You're in control")
        XCTAssertEqual(observedStatusTexts.value.first, "Paused · Waiting for you")
        XCTAssertTrue(state.isVoiceActive)
        XCTAssertNil(monitor.activeYieldFence, "Fresh frame at 500.8 must clear the yield fence")

        let nackPrompt = await transport.userTexts[1].text
        XCTAssertTrue(nackPrompt.contains("[User input interruption] NACK user-input scope=click"))
        XCTAssertTrue(nackPrompt.contains("picture=500.800"))
        XCTAssertEqual(nackPrompt.components(separatedBy: "-> skipped").count - 1, 2)
        XCTAssertTrue(nackPrompt.contains("do not repeat actions blindly"))
    }

    // MARK: - 6. Own-Window Clicks, Bare Modifier Before ⌃⌥Space, Held Modifier Guard, and Double-Escape Emergency Hard Stop

    @MainActor
    func testOwnWindowClicksBareModifierBeforeHotKeyCauseZeroFalseYieldsAndDoubleEscapeHardStops() async throws {
        let registry = SkydiveOwnWindowRegistry()
        let inkCloseRect = CGRect(x: 700, y: 300, width: 28, height: 28)
        let composerRect = CGRect(x: 560, y: 40, width: 392, height: 56)
        registry.register(windowNumber: 81001, screenRectCG: inkCloseRect)
        registry.register(windowNumber: 81002, screenRectCG: composerRect)

        let monitor = PhysicalInputMonitor(ownWindowRegistry: registry, quietPeriods: .zero)
        monitor.setObservationActive(true)
        let yieldCount = SharedLockedBox(0)
        monitor.setOnPhysicalYield { _ in yieldCount.mutate { $0 += 1 } }

        let triggeredHotKeyIDs = SharedLockedBox<[UInt32]>([])
        let manager = makeHotKeyManager(monitor: monitor) { id in
            triggeredHotKeyIDs.mutate { $0.append(id) }
        }
        defer { manager.stop() }

        // 6a. Clicking Ink `×` and Composer rects via CGEventTap (where windowNumber == nil/0) -> 0 false yields!
        let inkClick = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 714, y: 314), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDown, event: inkClick, timestampMonotonic: 10.0))

        let composerClick = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 700, y: 68), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDown, event: composerClick, timestampMonotonic: 10.1))

        XCTAssertEqual(yieldCount.value, 0, "Clicking own Ink × or Composer window must cause 0 false yields")
        XCTAssertNil(monitor.activeYieldFence)

        // 6b. Bare modifier presses (⌃ then ⌃⌥) followed by ⌃⌥Space global hotkey and release -> 0 false yields!
        let ctrlFlags = try XCTUnwrap(CGEvent(source: nil))
        ctrlFlags.type = .flagsChanged
        ctrlFlags.flags = [.maskControl]
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: ctrlFlags, timestampMonotonic: 10.2))

        let ctrlOptFlags = try XCTUnwrap(CGEvent(source: nil))
        ctrlOptFlags.type = .flagsChanged
        ctrlOptFlags.flags = [.maskControl, .maskAlternate]
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: ctrlOptFlags, timestampMonotonic: 10.25))

        let voiceHotKeyDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Space), keyDown: true))
        voiceHotKeyDown.flags = [.maskControl, .maskAlternate]
        XCTAssertTrue(
            manager.handleTapCGEvent(type: .keyDown, event: voiceHotKeyDown, timestampMonotonic: 10.30),
            "⌃⌥Space must be matched and swallowed as a global hotkey"
        )

        let clearFlags = try XCTUnwrap(CGEvent(source: nil))
        clearFlags.type = .flagsChanged
        clearFlags.flags = []
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: clearFlags, timestampMonotonic: 10.35))

        XCTAssertEqual(yieldCount.value, 0, "Bare modifier keys before ⌃⌥Space must cause 0 false yields")
        XCTAssertNil(monitor.activeYieldFence)
        XCTAssertTrue(monitor.activePhysicalModifiers.isEmpty)

        let hotKeyDelivered = await waitUntil { triggeredHotKeyIDs.value == [1] }
        XCTAssertTrue(hotKeyDelivered)

        // 6c. While a physical modifier (`⌘`) is actively HELD down, conflicting keyboard/click dispatch is blocked,
        //     and clears cleanly once released (still without hard-killing).
        let cmdFlags = try XCTUnwrap(CGEvent(source: nil))
        cmdFlags.type = .flagsChanged
        cmdFlags.flags = [.maskCommand]
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: cmdFlags, timestampMonotonic: 11.0))
        XCTAssertEqual(monitor.activePhysicalModifiers, [.maskCommand])
        XCTAssertNotNil(
            monitor.activeConflict(for: SkydiveAppEvent.Command(kind: .press, keyToken: "a"), pictureTime: 10.9, now: 11.05),
            "Held physical modifier must block conflicting keyboard command while held"
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: clearFlags, timestampMonotonic: 11.1))
        XCTAssertNil(
            monitor.activeConflict(for: SkydiveAppEvent.Command(kind: .press, keyToken: "a"), pictureTime: 10.9, now: 11.15)
        )

        // 6d. While `isTextComposing == true`, typing physical keys causes 0 false yields.
        monitor.setTextComposing(true)
        let composingKey = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_H), keyDown: true))
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: composingKey, timestampMonotonic: 12.0))
        XCTAssertEqual(yieldCount.value, 0)
        monitor.setTextComposing(false)

        // 6e. Double-Escape remains an immediate emergency hard stop even while yielded in "You're in control".
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let hardStopMonitor = PhysicalInputMonitor(
            quietPeriods: .init(pointerMs: 5000, keyboardMs: 5000, clickMs: 5000)
        )
        var env = DesktopEnvironment.live
        env.captureFrame = { _ in self.makeFrame(capturedAtMonotonic: 600.0) }
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: hardStopMonitor
        )
        session.monotonicNowProvider = { 600.5 }

        session.submitTextPrompt("Long running task")
        let started = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(started)

        XCTAssertTrue(
            hardStopMonitor.recordObservedMouseEvent(
                at: CGPoint(x: 900, y: 500),
                isMouseButtonDown: true,
                timestamp: 600.5
            )
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click left\n"))

        let enteredYield = await waitUntil { session.yieldingToPhysicalInput && state.blossomStatus.taskTitle == "You're in control" }
        XCTAssertTrue(enteredYield)

        let escOutcome = session.handleDoubleEscape()
        XCTAssertEqual(escOutcome, .interruptedActiveTurn)
        XCTAssertFalse(session.yieldingToPhysicalInput)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(hardStopMonitor.isObservationActive)
    }

    // MARK: - 7. Synthetic ⌥K / ⌃⌥Space Never Self-Triggers Hotkeys or Wipes Real Modifiers

    @MainActor
    func testSyntheticHotKeyDoesNotTriggerHandlerOrWipeRealModifiers() async throws {
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        monitor.setObservationActive(true)
        let triggeredIDs = SharedLockedBox<[UInt32]>([])
        let manager = makeHotKeyManager(monitor: monitor) { id in
            triggeredIDs.mutate { $0.append(id) }
        }
        defer { manager.stop() }

        // User is physically holding Command.
        let realCmd = try XCTUnwrap(CGEvent(source: nil))
        realCmd.type = .flagsChanged
        realCmd.flags = [.maskCommand]
        XCTAssertFalse(manager.handleTapCGEvent(type: .flagsChanged, event: realCmd, timestampMonotonic: 100.0))
        XCTAssertEqual(monitor.activePhysicalModifiers, [.maskCommand])

        // Agent synthesizes `⌥K` and `⌃⌥Space` through production `VirtualInput.makeKeyEvent`.
        let synthOptK = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_ANSI_K), down: true, flags: [.maskAlternate])
        )
        XCTAssertFalse(
            manager.handleTapCGEvent(type: .keyDown, event: synthOptK, timestampMonotonic: 100.05),
            "Synthetic ⌥K must pass through without being swallowed as a Skydive hotkey"
        )

        let synthCtrlOptSpace = try XCTUnwrap(
            VirtualInput.makeKeyEvent(
                keyCode: CGKeyCode(kVK_Space),
                down: true,
                flags: [.maskControl, .maskAlternate]
            )
        )
        XCTAssertFalse(
            manager.handleTapCGEvent(type: .keyDown, event: synthCtrlOptSpace, timestampMonotonic: 100.10),
            "Synthetic ⌃⌥Space must pass through without being swallowed as a Skydive hotkey"
        )

        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(triggeredIDs.value.isEmpty, "Synthetic ⌥K / ⌃⌥Space must NEVER trigger hotkey callbacks")
        XCTAssertEqual(
            monitor.activePhysicalModifiers,
            [.maskCommand],
            "Synthetic hotkey must NEVER wipe real held physical modifiers"
        )
    }

    // MARK: - 8. Bare Cmd Hold -> Yield -> Release -> Full DesktopSession Recovery (No 24-Retry Failure)

    @MainActor
    func testBareCommandHoldYieldReleaseRecoversCleanlyWithout24RetryFailure() async throws {
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let clock = SharedLockedBox<CFAbsoluteTime>(700.0)
        let executedKeys = SharedLockedBox<[String]>([])
        let sleepPolls = SharedLockedBox(0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            self.makeFrame(capturedAtMonotonic: clock.value)
        }
        env.pressKeysAction = { key, _ in
            executedKeys.mutate { $0.append(key) }
            return true
        }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in
            var poll = 0
            sleepPolls.mutate {
                $0 += 1
                poll = $0
            }
            // Simulate user releasing Command on poll 2, then time advancing before fresh capture.
            if poll == 2 {
                clock.value = 700.6
                _ = monitor.recordObservedFlagsChanged(flags: [], timestamp: 700.6)
                clock.value = 700.8
            }
        }

        session.submitTextPrompt("Type shortcut")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // User holds bare Command at t = 700.3 (does NOT fire onPhysicalYield directly; conflict happens at dispatch).
        clock.value = 700.3
        _ = monitor.recordObservedFlagsChanged(flags: [.maskCommand], timestamp: 700.3)
        XCTAssertNil(monitor.activeYieldFence, "Bare modifier hold alone must not emit an unprovoked fence")

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press a\npress b\n"))

        // Recovery must succeed once Command is released and fresh frame at 700.8 > 700.6 is captured!
        let recovered = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(recovered, "Bare modifier hold -> release must recover cleanly instead of exhausting 24 retries")
        XCTAssertNil(state.lastError, "Turn must NOT fail after modifier release: \(state.lastError ?? "")")
        XCTAssertTrue(executedKeys.value.isEmpty)
        XCTAssertNil(monitor.activeYieldFence)
        XCTAssertFalse(session.executionPermit.hasBlocker(.physicalYield), "New permit must never carry an orphan physicalYield blocker")

        let nackPrompt = await transport.userTexts[1].text
        XCTAssertTrue(nackPrompt.contains("[User input interruption] NACK user-input scope=keyboard"))
        XCTAssertTrue(nackPrompt.contains("picture=700.800"))
    }

    // MARK: - 9. Mid-Capture User Input Invalidates Frame via Capture-Start Timestamp

    @MainActor
    func testMidCaptureUserInputRejectsFrameWhoseCaptureStartedBeforeInput() async throws {
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let clock = SharedLockedBox<CFAbsoluteTime>(800.0)
        let captureAttempt = SharedLockedBox(0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            var attempt = 0
            captureAttempt.mutate {
                attempt = $0
                $0 += 1
            }
            if attempt == 0 {
                return self.makeFrame(capturedAtMonotonic: 800.0)
            }
            if attempt == 1 {
                // Capture STARTED at clock = 800.5; MID-CAPTURE at 800.55 user clicks again!
                // Even if the raw frame constructor stamps 800.60 at completion, `captureLatestFrame`
                // clamps `capturedAtMonotonic` to capture-start (800.50 <= 800.55) so it MUST be rejected!
                clock.value = 800.55
                _ = monitor.recordObservedMouseEvent(
                    at: CGPoint(x: 900, y: 400),
                    isMouseButtonDown: true,
                    trackButtonHold: true,
                    timestamp: 800.55
                )
                monitor.recordObservedMouseUp(buttonNumber: 0, timestamp: 800.56)
                clock.value = 800.60
                return self.makeFrame(capturedAtMonotonic: 800.60)
            }
            // Attempt 2 starts cleanly at clock = 800.80 (> 800.56) -> MUST be accepted!
            return self.makeFrame(capturedAtMonotonic: clock.value)
        }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in
            clock.mutate { $0 = max($0 + 0.2, 800.80) }
        }

        session.submitTextPrompt("Click button")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // First physical click at 800.40 -> clickUp at 800.41 -> clock advances to 800.50 before capture attempt 1 starts.
        clock.value = 800.40
        _ = monitor.recordObservedMouseEvent(at: CGPoint(x: 850, y: 400), isMouseButtonDown: true, trackButtonHold: true, timestamp: 800.40)
        monitor.recordObservedMouseUp(buttonNumber: 0, timestamp: 800.41)
        clock.value = 800.50

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click left\n"))

        let nackSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(nackSent)
        XCTAssertEqual(captureAttempt.value, 3, "Initial (0) + mid-capture invalidated (1) + genuinely fresh (2) = 3 captures")
        let nackPrompt = await transport.userTexts[1].text
        XCTAssertTrue(nackPrompt.contains("picture=800.800"), "Accepted picture must be post-mid-capture frame: \(nackPrompt)")
    }

    // MARK: - 10. Local Mid-Batch Post-Action Screenshot Never Unlocks Earlier-Generation Late Click

    @MainActor
    func testLocalPostActionScreenshotDoesNotUnlockEarlierGenerationLateClick() async throws {
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let clock = SharedLockedBox<CFAbsoluteTime>(900.0)
        let executedClicks = SharedLockedBox(0)
        let executedKeys = SharedLockedBox<[String]>([])
        let captureCalls = SharedLockedBox(0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in
            var idx = 0
            captureCalls.mutate {
                idx = $0
                $0 += 1
            }
            if idx == 0 {
                return self.makeFrame(capturedAtMonotonic: 900.0)
            }
            if idx == 1 {
                // Local mid-batch post-action screenshot after `press left` at t = 900.6 (> 900.3 pointer yield!).
                clock.value = 900.6
                return self.makeFrame(capturedAtMonotonic: 900.6)
            }
            // Fresh recovery capture at t = 901.0 for the NACK continuation.
            clock.value = 901.0
            return self.makeFrame(capturedAtMonotonic: 901.0)
        }
        env.pressKeysAction = { key, _ in
            executedKeys.mutate { $0.append(key) }
            // Non-conflicting `.pointer` yield occurs during `press left` at t = 900.3.
            // `press left` completes, then mid-batch capture #1 runs at 900.6.
            clock.value = 900.3
            _ = monitor.recordObservedMouseEvent(
                at: CGPoint(x: 700, y: 400),
                timestamp: 900.3,
                deltaX: 24.0,
                deltaY: 0.0
            )
            return true
        }
        env.clickAction = { _, _, _, _ in
            executedClicks.mutate { $0 += 1 }
        }
        env.postActionSleep = { _ in }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor,
            maxBatchScreenshots: 3 // enables local mid-batch post-step screenshots
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in }

        session.submitTextPrompt("Navigate then click")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)
        XCTAssertEqual(session.modelObservedPictureTime, 900.0, accuracy: 0.001)

        // Same model response (which ONLY ever saw picture t = 900.0) emits `press left` then `click left`.
        // Even though local mid-batch capture #1 happens at t = 900.6 > 900.3, `modelObservedPictureTime`
        // remains 900.0, so `click left` MUST STILL be blocked and yield with NACK!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press left\nclick left\n"))

        let nackSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(nackSent)
        XCTAssertEqual(executedKeys.value, ["left"])
        XCTAssertEqual(executedClicks.value, 0, "Local post-action screenshot (900.6) MUST NOT unlock late click from generation observing 900.0")
        let nackPrompt = await transport.userTexts[1].text
        XCTAssertTrue(nackPrompt.contains("[User input interruption] NACK user-input scope=pointer"))
    }

    // MARK: - 11. Agent `hold left` During SSE Idle Gap Immediately Releases Held Inputs on Physical Takeover

    @MainActor
    func testHoldLeftDuringSSEIdleGapImmediatelyReleasesOnPhysicalPointerOrScroll() async throws {
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let clock = SharedLockedBox<CFAbsoluteTime>(1100.0)

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in self.makeFrame(capturedAtMonotonic: clock.value) }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in clock.mutate { $0 += 0.2 } }

        session.submitTextPrompt("Drag window")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Response streams ONLY `hold left\n` and then pauses (SSE idle gap: no executing or queued commands!).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold left\n"))

        let heldButton = await waitUntil {
            session.commandExecutor.state.hasHeldButtons && session.pendingCommandCount == 0
        }
        XCTAssertTrue(heldButton, "Agent must be holding left mouse button during SSE idle gap")

        // User moves physical mouse (>= 16pt) while NO command is executing or queued!
        clock.value = 1100.4
        XCTAssertTrue(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 650, y: 380),
                timestamp: 1100.4,
                deltaX: 25.0,
                deltaY: 0.0
            )
        )

        let released = await waitUntil { !session.commandExecutor.state.hasHeldButtons }
        XCTAssertTrue(released, "Physical pointer yield during SSE idle gap must immediately release held mouse button")
        let nackSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(nackSent)
    }

    // MARK: - 12. External mouseUp Advances Epoch, Trackpad Momentum Ignored, Own-Window Drag / Menu / Escape / AutoRepeat / Warp Echo

    @MainActor
    func testMouseUpEpochMomentumScrollOwnWindowDragComposingExternalAndWarpEcho() throws {
        let registry = SkydiveOwnWindowRegistry()
        let composerRect = CGRect(x: 560, y: 40, width: 392, height: 56)
        registry.register(windowNumber: 91001, screenRectCG: composerRect)

        let monitor = PhysicalInputMonitor(ownWindowRegistry: registry, quietPeriods: .zero)
        monitor.setObservationActive(true)
        let yieldCount = SharedLockedBox(0)
        monitor.setOnPhysicalYield { _ in yieldCount.mutate { $0 += 1 } }

        let manager = makeHotKeyManager(monitor: monitor)
        defer { manager.stop() }

        // 12a. Trackpad momentum scroll tail (`scrollWheelEventMomentumPhase != 0`) MUST be ignored.
        let momentumScroll = try XCTUnwrap(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -24, wheel2: 0, wheel3: 0)
        )
        momentumScroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        XCTAssertFalse(manager.handleTapCGEvent(type: .scrollWheel, event: momentumScroll, timestampMonotonic: 10.0))
        XCTAssertEqual(yieldCount.value, 0, "Trackpad momentum tail must be ignored")
        XCTAssertNil(monitor.activeYieldFence)

        // 12b. Own-window drag: mouseDown inside Composer -> drag far OUTSIDE old rect -> mouseUp -> 0 false yields!
        let downInComposer = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 620, y: 65), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDown, event: downInComposer, timestampMonotonic: 10.1))

        let dragOutsideOldRect = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: 1100, y: 420), mouseButton: .left)
        )
        dragOutsideOldRect.setDoubleValueField(.mouseEventDeltaX, value: 480)
        dragOutsideOldRect.setDoubleValueField(.mouseEventDeltaY, value: 355)
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDragged, event: dragOutsideOldRect, timestampMonotonic: 10.2))

        let upOutsideOldRect = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 1100, y: 420), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseUp, event: upOutsideOldRect, timestampMonotonic: 10.3))
        XCTAssertEqual(yieldCount.value, 0, "Dragging own Composer outside its initial rect must NOT trigger yield")
        XCTAssertNil(monitor.activeYieldFence)

        // 12c. Active own MenuBar NSMenu ignores clicks/scrolls cleanly.
        monitor.setOwnMenuActive(true)
        let menuClick = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 1200, y: 120), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDown, event: menuClick, timestampMonotonic: 10.4))
        XCTAssertEqual(yieldCount.value, 0)
        monitor.setOwnMenuActive(false)

        // 12d. CGWarp echo landing on recent warp target with jump delta MUST be filtered BEFORE accumulating 16pt!
        monitor.recordProgrammaticWarp(to: CGPoint(x: 800, y: 500), timestamp: 11.0)
        XCTAssertFalse(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 800, y: 500),
                timestamp: 11.01,
                deltaX: 300.0,
                deltaY: 0.0
            ),
            "Programmatic CGWarp echo landing on warp target must be rejected before 16pt delta accumulation"
        )
        XCTAssertEqual(monitor.accumulatedPhysicalMovePoints, 0.0, accuracy: 0.001)
        XCTAssertNil(monitor.activeYieldFence)

        // 12e. Bare Escape first tap must NOT spawn a competing `.keyboard` yield fence.
        let escEv = try XCTUnwrap(
            CGEvent(keyboardEventSource: nil, virtualKey: DoubleEscapeDetector.escapeKeyCode, keyDown: true)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: escEv, timestampMonotonic: 11.5))
        XCTAssertNil(monitor.activeYieldFence, "First Escape press belongs to DoubleEscapeDetector, not keyboard yield")

        // 12f. While `isTextComposing == true`, clicking OUTSIDE Composer still yields!
        monitor.setTextComposing(true)
        let externalClickWhileComposing = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 1200, y: 600), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDown, event: externalClickWhileComposing, timestampMonotonic: 12.0))
        XCTAssertEqual(monitor.activeYieldFence?.scope, .click)
        XCTAssertEqual(monitor.heldPhysicalMouseButtons, [0])

        // Releasing an exempted right button on Composer must NOT clear the held external left button (0)!
        let rightDownOwn = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: CGPoint(x: 620, y: 65), mouseButton: .right)
        )
        let rightUpOwn = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: CGPoint(x: 620, y: 65), mouseButton: .right)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .rightMouseDown, event: rightDownOwn, timestampMonotonic: 12.1))
        XCTAssertFalse(manager.handleTapCGEvent(type: .rightMouseUp, event: rightUpOwn, timestampMonotonic: 12.2))
        XCTAssertEqual(monitor.heldPhysicalMouseButtons, [0], "Releasing exempted own-window right button must not clear external held left button")

        // 12g. External `mouseUp` advances `pictureRequiredAfter`, `latestMonotonic`, and `revision`!
        let revBeforeUp = try XCTUnwrap(monitor.activeYieldFence?.revision)
        let leftUpExternal = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 1200, y: 600), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseUp, event: leftUpExternal, timestampMonotonic: 12.5))
        XCTAssertTrue(monitor.heldPhysicalMouseButtons.isEmpty)
        let fenceAfterUp = try XCTUnwrap(monitor.activeYieldFence)
        XCTAssertGreaterThan(fenceAfterUp.revision, revBeforeUp, "External mouseUp must advance fence revision")
        XCTAssertEqual(fenceAfterUp.pictureRequiredAfter, 12.5, accuracy: 0.001, "External mouseUp must advance pictureRequiredAfter")
        XCTAssertEqual(fenceAfterUp.latestMonotonic, 12.5, accuracy: 0.001)
        XCTAssertNil(monitor.satisfyFenceIfFresh(pictureTime: 12.4, now: 13.0), "Picture predating mouseUp must be rejected")
        XCTAssertNotNil(monitor.satisfyFenceIfFresh(pictureTime: 12.6, now: 13.0))
        monitor.setTextComposing(false)

        // 12h. Held key auto-repeat extends keyboard fence activity until `keyUp`.
        let bsDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: true))
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: bsDown, timestampMonotonic: 20.0))
        let bsRepeat = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: true))
        bsRepeat.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: bsRepeat, timestampMonotonic: 20.8))
        XCTAssertEqual(monitor.activeYieldFence?.latestMonotonic ?? 0, 20.8, accuracy: 0.001)
        XCTAssertTrue(monitor.hasActivePhysicalHolds(for: .keyboard), "Held physical Backspace must keep keyboard hold active")
        let bsUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: false))
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyUp, event: bsUp, timestampMonotonic: 21.0))
        XCTAssertFalse(monitor.hasActivePhysicalHolds(for: .keyboard))
        XCTAssertEqual(monitor.activeYieldFence?.pictureRequiredAfter ?? 0, 21.0, accuracy: 0.001)
    }

    // MARK: - 13. LLM Thinking Gap Instant Hardware Cursor Return + Steering Stale-Picture NACK Safety

    @MainActor
    func testLLMThinkingGapDismissesAgentCursorImmediatelyWithoutSpuriousNACK() async throws {
        _ = NSApplication.shared
        let state = AppState()
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        var restoredWarps: [CGPoint] = []
        let guardCoord = SystemCursorVisibilityGuard(operations: .init())
        let controller = AgentCursorPanelController(
            state: state,
            visibilityGuard: guardCoord,
            physicalMonitor: monitor,
            cursorLocationProvider: { CGPoint(x: 150, y: 200) },
            warpHardwareCursor: { pt in restoredWarps.append(pt) }
        )
        defer { controller.forceCleanupForTermination() }

        var env = DesktopEnvironment.live
        env.captureFrame = { _ in self.makeFrame(capturedAtMonotonic: 1300.0) }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { 1300.2 }

        session.submitTextPrompt("Inspect page")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Simulate AgentCursor still visible from prior pointer step while LLM is thinking (no executing or queued commands).
        state.agentCursorTarget = CGPoint(x: 800, y: 400)
        state.agentCursorVisible = true
        session.syncPhysicalYieldDispatchState()
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertEqual(guardCoord.hideDepth, 1)

        // User physically moves mouse during LLM thinking gap!
        XCTAssertTrue(
            monitor.recordObservedMouseEvent(
                at: CGPoint(x: 500, y: 350),
                timestamp: 1300.2,
                deltaX: 25.0,
                deltaY: 0.0
            )
        )

        let cursorReturned = await waitUntil { !state.agentCursorVisible && !controller.isPanelVisible }
        XCTAssertTrue(cursorReturned, "Physical pointer move during LLM thinking must immediately restore real hardware cursor")
        XCTAssertEqual(guardCoord.hideDepth, 0)
        XCTAssertTrue(restoredWarps.isEmpty, "Must return hardware cursor at user's live position without warp-back")
        XCTAssertFalse(session.yieldingToPhysicalInput, "Should not fire a spurious NACK continuation when no conflicting command exists")
        let textsCount = await transport.userTexts.count
        XCTAssertEqual(textsCount, 1)
    }

    @MainActor
    func testVoiceDrainNeverEmitsNACKWithStalePicture() async throws {
        let state = AppState()
        state.isVoiceActive = true
        let transport = SharedMockRealtimeTransport()
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        let clock = SharedLockedBox<CFAbsoluteTime>(1400.0)

        var env = DesktopEnvironment.live
        // Always return stale picture (1400.0 <= 1400.5 physical click timestamp) to prove
        // voice drain NEVER fabricates a fresh-picture NACK when `satisfyFenceIfFresh` fails!
        env.captureFrame = { _ in self.makeFrame(capturedAtMonotonic: 1400.0) }

        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env,
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in }

        session.submitTextPrompt("Click link")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Physical click at 1400.5 records an active fence.
        clock.value = 1400.5
        _ = monitor.recordObservedMouseEvent(at: CGPoint(x: 900, y: 500), isMouseButtonDown: true, timestamp: 1400.5)
        monitor.recordObservedMouseUp(buttonNumber: 0, timestamp: 1400.51)

        // User speaks a follow-up update while screenshot remains stale at 1400.0.
        session.dispatchEventForTesting(
            .userTranscript(
                "不要点了，改成滚动到底部",
                isFinal: true,
                utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.08, meanRMS: 0.04, speechDurationMs: 400, frameCount: 10),
                itemID: "steer-stale-1"
            ),
            telemetryUtteranceID: "steer-stale-1"
        )
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)

        let drainedSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(drainedSent)
        let drainedPrompt = await transport.userTexts[1].text
        XCTAssertTrue(drainedPrompt.contains("不要点了，改成滚动到底部"), drainedPrompt)
        XCTAssertFalse(
            drainedPrompt.contains("[User input interruption] NACK"),
            "Voice drain MUST NOT emit a fresh-picture NACK when pictureTime <= pictureRequiredAfter: \(drainedPrompt)"
        )
    }

    // MARK: - 14. P1-1 Pre-Held Drag Pause & P1-2 Hardware Reconciliation Epoch Advance

    @MainActor
    func testPreHeldMouseDragPauseNeverExpiresQuietPeriodUntilMouseUp() throws {
        let heldButtons = SharedLockedBox<Set<Int>>([0]) // Left button ALREADY held before observation starts!
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { heldButtons.value.contains($0) },
            isKeyDown: { _ in false },
            modifierFlags: { [] }
        )

        // 14a. Observation start seeds pre-held primary mouse button immediately.
        let seededMonitor = PhysicalInputMonitor(quietPeriods: .init(pointerMs: 100, keyboardMs: 100, clickMs: 100), hardwareHoldProbe: probe)
        seededMonitor.setObservationActive(true)
        XCTAssertEqual(seededMonitor.heldPhysicalMouseButtons, [0], "Observation start must seed already-held primary mouse button")
        XCTAssertTrue(seededMonitor.hasActivePhysicalHolds(for: .click, now: 10.0))

        // 14b. External `mouseDragged` without prior `mouseDown` also tracks the held button so pausing
        //      mid-drag well past the quiet period NEVER clears the fence prematurely!
        let dragMonitor = PhysicalInputMonitor(quietPeriods: .init(pointerMs: 100, keyboardMs: 100, clickMs: 100), hardwareHoldProbe: probe)
        dragMonitor.setObservationActive(true)
        let manager = makeHotKeyManager(monitor: dragMonitor)
        defer { manager.stop() }

        let dragEv = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: 900, y: 500), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseDragged, event: dragEv, timestampMonotonic: 50.0))
        XCTAssertEqual(dragMonitor.activeYieldFence?.scope, .click)
        XCTAssertEqual(dragMonitor.heldPhysicalMouseButtons, [0])

        // Pause mid-drag for 5 full seconds (50x the 100ms quiet period) while still holding button 0:
        XCTAssertTrue(dragMonitor.hasActivePhysicalHolds(for: .click, now: 55.0))
        XCTAssertNil(
            dragMonitor.satisfyFenceIfFresh(pictureTime: 55.0, now: 55.0),
            "Pausing mid-drag while still holding mouse button must NOT expire quiet period"
        )
        XCTAssertNotNil(dragMonitor.activeYieldFence)

        // Release button 0 at t = 56.0 -> epoch advances to 56.0, quiet ends at 56.1 -> picture at 56.2 clears!
        heldButtons.value = []
        let upEv = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 900, y: 500), mouseButton: .left)
        )
        XCTAssertFalse(manager.handleTapCGEvent(type: .leftMouseUp, event: upEv, timestampMonotonic: 56.0))
        XCTAssertTrue(dragMonitor.heldPhysicalMouseButtons.isEmpty)
        XCTAssertNil(dragMonitor.satisfyFenceIfFresh(pictureTime: 55.9, now: 56.2), "Pre-release screenshot must be rejected")
        XCTAssertNotNil(dragMonitor.satisfyFenceIfFresh(pictureTime: 56.2, now: 56.2))
    }

    @MainActor
    func testHardwareReconciliationRemovingReleasedButtonOrKeyBeforeEventStillAdvancesEpoch() throws {
        let heldButtons = SharedLockedBox<Set<Int>>([0])
        let heldKeys = SharedLockedBox<Set<CGKeyCode>>([CGKeyCode(kVK_Delete)])
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { heldButtons.value.contains($0) },
            isKeyDown: { heldKeys.value.contains($0) },
            modifierFlags: { [] }
        )

        // 14c. Mouse button released in hardware BEFORE mouseUp event arrives:
        let btnMonitor = PhysicalInputMonitor(quietPeriods: .zero, hardwareHoldProbe: probe)
        btnMonitor.setObservationActive(true)
        let btnMgr = makeHotKeyManager(monitor: btnMonitor)
        defer { btnMgr.stop() }

        let downEv = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 900, y: 500), mouseButton: .left)
        )
        XCTAssertFalse(btnMgr.handleTapCGEvent(type: .leftMouseDown, event: downEv, timestampMonotonic: 100.0))
        let revBeforeReconcile = try XCTUnwrap(btnMonitor.activeYieldFence?.revision)

        // Hardware transitions button 0 -> released at t = 100.5 BEFORE mouseUp callback fires!
        heldButtons.value = []
        // Reconciliation detects release at now = 100.5 and MUST advance pictureRequiredAfter to 100.5 & bump revision.
        XCTAssertNil(
            btnMonitor.satisfyFenceIfFresh(pictureTime: 100.4, now: 100.5),
            "Pre-release screenshot (100.4 <= 100.5) MUST be rejected when hardware reconciliation cleared the button before mouseUp"
        )
        let fenceAfterBtnReconcile = try XCTUnwrap(btnMonitor.activeYieldFence)
        XCTAssertGreaterThan(fenceAfterBtnReconcile.revision, revBeforeReconcile)
        XCTAssertEqual(fenceAfterBtnReconcile.pictureRequiredAfter, 100.5, accuracy: 0.001)

        // Subsequent late mouseUp (which sees empty set) cannot regress or clear fence for stale 100.4 picture.
        let lateUpEv = try XCTUnwrap(
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 900, y: 500), mouseButton: .left)
        )
        XCTAssertFalse(btnMgr.handleTapCGEvent(type: .leftMouseUp, event: lateUpEv, timestampMonotonic: 100.51))
        XCTAssertNil(btnMonitor.satisfyFenceIfFresh(pictureTime: 100.4, now: 100.6))
        XCTAssertNotNil(btnMonitor.satisfyFenceIfFresh(pictureTime: 100.6, now: 100.6), "Post-release screenshot (100.6 > 100.5) clears fence cleanly")

        // 14d. Physical key released in hardware BEFORE keyUp event arrives:
        let keyMonitor = PhysicalInputMonitor(quietPeriods: .zero, hardwareHoldProbe: probe)
        keyMonitor.setObservationActive(true)
        let keyMgr = makeHotKeyManager(monitor: keyMonitor)
        defer { keyMgr.stop() }

        let keyDownEv = try XCTUnwrap(
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: true)
        )
        XCTAssertFalse(keyMgr.handleTapCGEvent(type: .keyDown, event: keyDownEv, timestampMonotonic: 200.0))
        let keyRevBefore = try XCTUnwrap(keyMonitor.activeYieldFence?.revision)

        // Hardware transitions Backspace -> released at t = 200.7 BEFORE keyUp callback fires!
        heldKeys.value = []
        XCTAssertNil(
            keyMonitor.satisfyFenceIfFresh(pictureTime: 200.5, now: 200.7),
            "Pre-release screenshot (200.5 <= 200.7) MUST be rejected when hardware reconciliation cleared the held key before keyUp"
        )
        let fenceAfterKeyReconcile = try XCTUnwrap(keyMonitor.activeYieldFence)
        XCTAssertGreaterThan(fenceAfterKeyReconcile.revision, keyRevBefore)
        XCTAssertEqual(fenceAfterKeyReconcile.pictureRequiredAfter, 200.7, accuracy: 0.001)

        XCTAssertNotNil(keyMonitor.satisfyFenceIfFresh(pictureTime: 200.8, now: 200.8))
    }
}

// MARK: - PhysicalInputMonitorTests (Synthetic Modifier Isolation & Hardware Hold Reconciliation)

final class PhysicalInputMonitorTests: XCTestCase {

    func testStaleSyntheticModifierClearedByEmptyHardwareHoldProbeDoesNotTrapClickInYoureInControl() throws {
        let liveHardwareModifiers = SharedLockedBox<CGEventFlags>([])
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { _ in false },
            isKeyDown: { _ in false },
            modifierFlags: { liveHardwareModifiers.value },
            initialModifierFlags: { liveHardwareModifiers.value }
        )

        let monitor = PhysicalInputMonitor(
            quietPeriods: .init(pointerMs: 100, keyboardMs: 100, clickMs: 100),
            hardwareHoldProbe: probe
        )
        monitor.setObservationActive(true)

        // Simulate a stale/synthetic Command flag entering `_activePhysicalModifiers` (e.g. lingering
        // after an earlier `press cmd+m` while physical `.hidSystemState` reports NO keys held).
        monitor.recordObservedFlagsChanged(flags: .maskCommand, isSyntheticEvent: false, timestamp: 100.0)
        XCTAssertEqual(monitor.activePhysicalModifiers, [.maskCommand])

        // Hardware probe reports empty (no physical modifier held): `activeConflict(for: click)` MUST
        // reconcile and clear `_activePhysicalModifiers` immediately instead of trapping `click`!
        let clickCmd = SkydiveAppEvent.Command(kind: .click, rawLine: "click", button: .left, clickCount: 1)
        let moveCmd = SkydiveAppEvent.Command(kind: .move, rawLine: "move 307,572", point: .init(x: 307, y: 572))
        XCTAssertNil(
            monitor.activeConflict(for: moveCmd, pictureTime: 99.0, now: 100.05),
            "Pointer move should not be trapped by cleared modifier state"
        )
        XCTAssertNil(
            monitor.activeConflict(for: clickCmd, pictureTime: 99.0, now: 100.096),
            "Stale/synthetic modifier flag cleared by empty hardwareHoldProbe.modifierFlags() must NOT trap `click` in \"You're in control\""
        )
        XCTAssertTrue(monitor.activePhysicalModifiers.isEmpty, "Reconciliation must clear stale _activePhysicalModifiers")
        XCTAssertNil(monitor.activeYieldFence, "Cleared stale modifier must not fabricate an active yield fence")

        // Negative control: genuine physical Command hold reported by hardware probe MUST still yield `click`!
        liveHardwareModifiers.value = .maskCommand
        monitor.recordObservedFlagsChanged(flags: .maskCommand, isSyntheticEvent: false, timestamp: 110.0)
        let realHoldConflict = try XCTUnwrap(
            monitor.activeConflict(for: clickCmd, pictureTime: 109.0, now: 110.05),
            "Genuine physical Command hold reported by hardwareHoldProbe must still pause `click`"
        )
        XCTAssertEqual(realHoldConflict.fence.scope, .keyboard)
        XCTAssertEqual(realHoldConflict.reason, "Physical modifier key held by user")

        // Turning observation off must also clear `_activePhysicalModifiers` cleanly.
        liveHardwareModifiers.value = []
        monitor.setObservationActive(false)
        XCTAssertTrue(monitor.activePhysicalModifiers.isEmpty, "Disabling observation must reset _activePhysicalModifiers")
    }

    func testVirtualInputMakeKeyEventUsesIsolatedPrivateSourceAndStampsSyntheticTag() throws {
        let downEv = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_ANSI_M), down: true, flags: .maskCommand)
        )
        let upEv = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: CGKeyCode(kVK_ANSI_M), down: false, flags: .maskCommand)
        )
        XCTAssertEqual(downEv.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(upEv.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertTrue(downEv.flags.contains(.maskCommand))
        XCTAssertTrue(upEv.flags.contains(.maskCommand))
        XCTAssertEqual(downEv.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_ANSI_M))
        XCTAssertEqual(upEv.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_ANSI_M))
    }

    @MainActor
    func testPhysicalYieldTelemetryIncludesReasonDistinguishingModifierHoldFromKeyDown() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-phys-yield-reason-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true, keepTextOverride: true)
        let transport = SharedMockRealtimeTransport()
        let heldMods = SharedLockedBox<CGEventFlags>([.maskCommand])
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { _ in false },
            isKeyDown: { _ in false },
            modifierFlags: { heldMods.value },
            initialModifierFlags: { heldMods.value }
        )
        let monitor = PhysicalInputMonitor(
            quietPeriods: .init(pointerMs: 20, keyboardMs: 20, clickMs: 20),
            hardwareHoldProbe: probe
        )
        let frame = makeSharedSyntheticFrame()
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 400) },
                clickAction: { _, _, _, _ in },
                postActionSleep: { _ in }
            ),
            physicalMonitor: monitor
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Click icon")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)

        // Physically hold Command so `click` triggers modifier-hold yield and logs exact `reason`.
        monitor.recordObservedFlagsChanged(flags: .maskCommand, isSyntheticEvent: false, timestamp: session.monotonicNowProvider())
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\n"))
        session.dispatchEventForTesting(.responseDone)

        let yielded = await waitUntil { session.state.blossomStatus.taskTitle == "You're in control" }
        XCTAssertTrue(yielded)
        heldMods.value = []

        telemetry.flush()
        let eventsURL = try XCTUnwrap(telemetry.fileURL)
        let lines = try String(contentsOf: eventsURL, encoding: .utf8).split(separator: "\n")
        let yieldEvent = lines.compactMap { line -> [String: Any]? in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["name"] as? String) == "input.physical_yield" else { return nil }
            return obj
        }.first
        XCTAssertEqual(yieldEvent?["scope"] as? String, "keyboard")
        XCTAssertEqual(yieldEvent?["reason"] as? String, "Physical modifier key held by user")
    }
}
