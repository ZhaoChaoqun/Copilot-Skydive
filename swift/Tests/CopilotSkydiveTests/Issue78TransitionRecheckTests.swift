import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue78TransitionRecheckTests: XCTestCase {
    @MainActor
    private final class Scenario {
        let session: DesktopSession
        let transport = SharedMockRealtimeTransport()
        let trace = SharedLockedBox<[String]>([])
        let pressedKeys = SharedLockedBox<[String]>([])
        let completed = SharedLockedBox(false)
        let captureAvailable = SharedLockedBox(true)

        init(
            spotlightStaysOpenOnEnter: Bool = false,
            spotlightSnapshot: (@Sendable () -> DesktopSession.SpotlightWindowSnapshot?)? = nil,
            maxBatchScreenshots: Int = 1,
            telemetry: TelemetryLogger = TelemetryLogger(enabledOverride: false)
        ) {
            let visible = SharedLockedBox(false)
            let frame = makeSharedSyntheticFrame()
            var env = DesktopEnvironment(
                captureFrame: { [trace, captureAvailable] fresh in
                    trace.mutate { $0.append(fresh ? "fresh frame" : "cached frame") }
                    return captureAvailable.value ? frame : nil
                },
                dockCheck: { _ in false },
                clickAction: { _, _, _, _ in },
                moveAction: { _ in },
                frontmostApp: { ("Fixture", "test.fixture", 101) },
                textAction: { _ in (true, nil) },
                pressKeysAction: { [pressedKeys] key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    if key == "enter" && !spotlightStaysOpenOnEnter { visible.value = false }
                    return true
                },
                postActionSleep: { _ in },
                symbolicShortcut: { name in
                    visible.value = name == "spotlight"
                    return (true, name)
                },
                isSpotlightVisible: { visible.value }
            )
            if spotlightSnapshot != nil { env.isSpotlightVisible = nil }
            session = DesktopSession(
                state: AppState(),
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
                realtime: transport,
                telemetry: telemetry,
                actionGate: ActionGate(),
                environment: env,
                maxBatchScreenshots: maxBatchScreenshots,
                executorSettings: DesktopInput.Settings(postEvents: false)
            )
            session.spotlightWindowSnapshotProvider = spotlightSnapshot
            session.onToolExecuted = { [trace] tool in
                XCTAssertTrue(tool.ok, tool.error ?? tool.name)
                trace.mutate { $0.append(tool.name) }
            }
            session.onTurnCompleted = { [completed] _, error in
                XCTAssertNil(error)
                completed.value = true
            }
        }

        func startTurn(_ prompt: String = "Open the requested item") async {
            completed.value = false
            let before = await transport.userTexts.count
            session.submitTextPrompt(prompt)
            let sent = await waitUntil { [transport] in await transport.userTexts.count > before }
            XCTAssertTrue(sent)
            let request = await transport.userTexts.last
            XCTAssertFalse(request?.text.contains("[Transition recheck]") ?? true)
        }

        func reply(_ wire: String, recheck: Bool) async throws {
            trace.value = []
            let before = await transport.userTexts.count
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(wire + "\n"))
            session.dispatchEventForTesting(.responseDone)
            // Wait for finalization, not just an empty command queue.
            let finalized = await waitUntil { [completed, transport] in
                if completed.value { return true }
                return await transport.userTexts.count > before
            }
            XCTAssertTrue(finalized, wire)
            let sent = await transport.userTexts
            XCTAssertEqual(completed.value, !recheck, wire)
            XCTAssertEqual(sent.count, before + (recheck ? 1 : 0), wire)
            if recheck {
                let verification = try XCTUnwrap(sent.last)
                XCTAssertTrue(verification.triggerResponse && verification.hasJPEG, wire)
                XCTAssertTrue(verification.text.contains("[Transition recheck]"), verification.text)
                XCTAssertFalse(verification.text.contains("stop: Stopped."))
                XCTAssertEqual(Array(trace.value.suffix(2)), ["stop", "fresh frame"], wire)
            } else {
                XCTAssertFalse(trace.value.contains("fresh frame"), wire)
            }
        }
    }

    @MainActor
    func testMissingPostActionFrameDoesNotTriggerBlindRetry() async throws {
        let run = Scenario()
        await run.startTurn("Submit the current form")
        run.captureAvailable.value = false
        run.session.onTurnCompleted = { [completed = run.completed] _, error in
            XCTAssertNotNil(error)
            completed.value = true
        }
        run.session.dispatchEventForTesting(.responseCreated)
        run.session.dispatchEventForTesting(.assistantTextDelta("press enter\nsleep 800\nstop\n"))
        run.session.dispatchEventForTesting(.responseDone)
        let done = await waitUntil { run.completed.value }
        XCTAssertTrue(done)
        let requests = await run.transport.userTexts.count
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(run.trace.value.suffix(4), ["press", "sleep", "stop", "fresh frame"])
    }

    @MainActor
    func testTrailingSoftSleepChecksFreshScreenAndPlainStopFinishes() async throws {
        for action in ["press tab\nmove 160,120\nclick", "hotkey show_desktop"] {
            let run = Scenario(maxBatchScreenshots: 3)
            await run.startTurn()
            try await run.reply("\(action)\nsleep 800\nstop\npress enter", recheck: true)
            XCTAssertEqual(Array(run.trace.value.suffix(3)), ["sleep", "stop", "fresh frame"])
            if action.hasSuffix("click") {
                // A pre-click screenshot is already available, but cannot verify the click.
                XCTAssertTrue(run.trace.value.prefix(while: { $0 != "click" }).contains("fresh frame"))
            }
            try await run.reply("stop", recheck: false)
            XCTAssertEqual(run.trace.value, ["stop"])
        }
    }

    private func makeRecheckLogger() -> TelemetryLogger {
        let events = FileManager.default.temporaryDirectory.appendingPathComponent("issue78-\(UUID()).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: events) }
        return TelemetryLogger(enabledOverride: true, saveScreenshotsOverride: false, eventsFileURL: events)
    }

    private func recheckEvents(_ log: TelemetryLogger) throws -> [[String: Any]] {
        log.flush()
        let events = try XCTUnwrap(log.fileURL)
        let lines = try String(contentsOf: events, encoding: .utf8).split(separator: "\n")
        return try lines.compactMap { row in
            let event = try JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any]
            guard event?["name"] as? String == "turn.unverified_transition_recheck" else { return nil }
            return event
        }
    }

    @MainActor
    func testRepeatedTransitionIsBoundedAndBudgetResetsOnNextUserTurn() async throws {
        let log = makeRecheckLogger()
        let run = Scenario(telemetry: log)
        let batch = "move 160,120\nclick\nsleep 800\nstop"
        for _ in 1...2 {
            await run.startTurn()
            try await run.reply(batch, recheck: true)
            try await run.reply(batch, recheck: false)
        }
        let turns = try recheckEvents(log).compactMap { $0["turn"] as? Int }
        XCTAssertEqual(turns, [1, 2])
    }

    @MainActor
    func testExplicitWaitVisualAnswersAndHangupTerminate() async throws {
        for tail in [
            "sleep 800 hard\nstop",
            "ink text1 white 10 200,200:Done\nsleep 800\nstop",
            "label 200,200 white id result : Done\nsleep 800\nstop",
            "sleep 800\nhangup"
        ] {
            let run = Scenario()
            await run.startTurn()
            try await run.reply("move 160,120\nclick\n\(tail)", recheck: false)
            XCTAssertEqual(run.trace.value.last, tail.hasSuffix("hangup") ? "hangup" : "stop")
            if tail.contains("Done") { XCTAssertTrue(run.session.state.currentTurnHasFormalVisualAnswer) }
        }
    }

    @MainActor
    func testStandaloneHardWaitAndExplicitCancelDoNotRequestVerification() async throws {
        let run = Scenario()
        await run.startTurn("Wait one second")
        try await run.reply("sleep 1000 hard\nstop", recheck: false)
        await run.startTurn("Cancel")
        try await run.reply("press esc\nsleep 800\nstop", recheck: false)
    }

    @MainActor
    func testSpotlightWithoutEnterOrStillOpenAfterEnterNeedsVerification() async throws {
        for enter in [false, true] {
            let run = Scenario(spotlightStaysOpenOnEnter: true)
            await run.startTurn()
            let query = "hotkey spotlight\ntext query"
            try await run.reply(enter ? "\(query)\npress enter\nstop" : "\(query)\nstop", recheck: true)
            XCTAssertEqual(run.trace.value.contains("press"), enter)
            try await run.reply("stop", recheck: false)
        }
        let closed = Scenario()
        await closed.startTurn()
        try await closed.reply("hotkey spotlight\ntext query\npress enter\nstop", recheck: false)
        XCTAssertEqual(closed.trace.value, ["hotkey", "text", "press", "stop"])
    }

    @MainActor
    func testUnsubmittedSearchDoesNotConsumeTheNextNavigationCheck() async throws {
        let run = Scenario()
        await run.startTurn()
        try await run.reply("hotkey spotlight\nsleep 250\ntext query\nsleep 800\nstop", recheck: true)
        try await run.reply("press enter\nsleep 800\nstop", recheck: true)
        try await run.reply("stop", recheck: false)
    }

    @MainActor
    func testReusedSpotlightFocusIsLocalToOneResponseWithOrWithoutStop() async throws {
        var focused = DesktopSession.SpotlightWindowSnapshot(campoOverlayWindowIDs: [81])
        focused.queryFocus = .window(81)
        for stop in [true, false] {
            let snapshot = SharedLockedBox(focused)
            let run = Scenario(spotlightSnapshot: { snapshot.value })
            await run.startTurn()
            let query = "hotkey spotlight\ntext query\n"
            run.session.dispatchEventForTesting(.responseCreated)
            run.session.dispatchEventForTesting(.assistantTextDelta(query + (stop ? "stop\n" : "")))
            run.session.dispatchEventForTesting(.responseDone)
            let continued = await waitUntil { await run.transport.userTexts.count == 2 }
            guard continued else { return XCTFail("Expected a new observation after the query") }
            let next = await run.transport.userTexts[1]
            XCTAssertEqual(next.text.contains("[Transition recheck]"), stop)
            XCTAssertEqual(run.pressedKeys.value, ["cmd+a", "backspace"])

            // The new response targets the app, not the old search window.
            snapshot.value = DesktopSession.SpotlightWindowSnapshot()
            try await run.reply("press tab\nstop", recheck: false)
            XCTAssertEqual(run.pressedKeys.value.last, "tab")
            XCTAssertEqual(run.trace.value, ["press", "stop"])
        }
    }

    @MainActor
    func testRepeatedUnsubmittedSearchWithSoftSleepUsesEachCheckOnce() async throws {
        let log = makeRecheckLogger()
        let run = Scenario(telemetry: log)
        let batch = "hotkey spotlight\ntext query\nsleep 800\nstop"
        await run.startTurn()
        try await run.reply(batch, recheck: true)
        try await run.reply(batch, recheck: true)
        try await run.reply(batch, recheck: false)
        let checks = try recheckEvents(log)
        XCTAssertEqual(checks.compactMap { $0["reason"] as? String }, ["spotlight_unresolved", "trailing_soft_sleep"])
        XCTAssertEqual(checks.compactMap { $0["recheck_index"] as? Int }, [1, 2])
    }

    @MainActor
    func testContinuationAndRecheckClearStalePressingKeyStatusTitleBeforeResponseCreated() async throws {
        // 1. Regular continuation after `press` + `sleep` must clear stale "Pressing key"
        //    immediately when `sendContinuationTurn` dispatches, before `response.created` arrives.
        let contRun = Scenario()
        await contRun.startTurn("Navigate right")
        contRun.session.dispatchEventForTesting(.responseCreated)
        contRun.session.dispatchEventForTesting(.assistantTextDelta("press right\nsleep 200\n"))
        let sawPressing = await waitUntil { contRun.session.state.blossomStatus.taskTitle == "Pressing key" }
        XCTAssertTrue(sawPressing, "Executing `press` must set BlossomStatusPill taskTitle to 'Pressing key'")

        contRun.session.dispatchEventForTesting(.responseDone)
        let sentContinuation = await waitUntil { await contRun.transport.userTexts.count == 2 }
        XCTAssertTrue(sentContinuation)
        XCTAssertEqual(
            contRun.session.state.blossomStatus.taskTitle,
            "",
            "Dispatching continuation turn must clear stale 'Pressing key' before response.created arrives"
        )
        XCTAssertEqual(contRun.session.state.phase, .thinking)
        let contPresentation = BlossomStatusPillPresentation.resolve(
            hudMode: SkydiveHUDMode.resolve(for: contRun.session.state),
            isMuted: contRun.session.state.isMuted,
            taskTitle: contRun.session.state.blossomStatus.taskTitle,
            hasError: contRun.session.state.lastError != nil
        )
        XCTAssertEqual(contPresentation.mode, .working)
        XCTAssertEqual(contPresentation.label, "Working")

        // 2. Transition recheck after `press enter` + `sleep 800` + `stop` must also clear
        //    stale "Pressing key" before the recheck response's `response.created` arrives.
        let recheckRun = Scenario()
        await recheckRun.startTurn("Submit the form")
        recheckRun.session.dispatchEventForTesting(.responseCreated)
        recheckRun.session.dispatchEventForTesting(.assistantTextDelta("press enter\nsleep 800\nstop\n"))
        let sawRecheckPressing = await waitUntil { recheckRun.session.state.blossomStatus.taskTitle == "Pressing key" }
        XCTAssertTrue(sawRecheckPressing)

        recheckRun.session.dispatchEventForTesting(.responseDone)
        let sentRecheck = await waitUntil { await recheckRun.transport.userTexts.count == 2 }
        XCTAssertTrue(sentRecheck)
        let lastRecheckRequest = await recheckRun.transport.userTexts.last
        let recheckRequest = try XCTUnwrap(lastRecheckRequest)
        XCTAssertTrue(recheckRequest.text.contains("[Transition recheck]"))
        XCTAssertEqual(
            recheckRun.session.state.blossomStatus.taskTitle,
            "",
            "Dispatching transition recheck must clear stale 'Pressing key' before response.created arrives"
        )
        XCTAssertEqual(recheckRun.session.state.phase, .thinking)
        let recheckPresentation = BlossomStatusPillPresentation.resolve(
            hudMode: SkydiveHUDMode.resolve(for: recheckRun.session.state),
            isMuted: recheckRun.session.state.isMuted,
            taskTitle: recheckRun.session.state.blossomStatus.taskTitle,
            hasError: recheckRun.session.state.lastError != nil
        )
        XCTAssertEqual(recheckPresentation.mode, .working)
        XCTAssertEqual(recheckPresentation.label, "Working")
    }
}
