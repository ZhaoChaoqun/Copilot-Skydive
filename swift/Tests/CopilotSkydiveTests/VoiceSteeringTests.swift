import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Test Doubles for G4 (Suspended Speculative Promotion) & G5 (Real ResponsesClient Rollback)

private actor SuspendedSpeculativeMockTransport: RealtimeTransport {
    var isConnected = true
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var userTexts: [String] = []
    var cancelResponseCount = 0

    let speculativeID = UUID()
    private let bufferedDeltas: [String]
    private var startedSpeculative = false
    private var promoteEnteredHandler: (@Sendable () -> Void)?
    private var promoteContinuation: CheckedContinuation<SpeculativePromotionResult, Never>?

    init(bufferedDeltas: [String]) {
        self.bufferedDeltas = bufferedDeltas
    }

    nonisolated var supportsSpeculativeResponses: Bool { true }

    func setPromoteEnteredHandler(_ handler: @escaping @Sendable () -> Void) {
        self.promoteEnteredHandler = handler
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async { cancelResponseCount += 1 }

    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        guard attempt?.isCancelled != true else { return nil }
        _ = attempt?.tryMarkDispatched()
        startedSpeculative = true
        return speculativeID
    }

    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        guard id == speculativeID else { return .failed(reason: "missing") }
        promoteEnteredHandler?()
        return await withCheckedContinuation { continuation in
            self.promoteContinuation = continuation
        }
    }

    func finishPromotion(responseGeneration: UInt64 = 101) {
        let snapshot = SpeculativePromotionSnapshot(
            id: speculativeID,
            receivedResponseCreated: true,
            bufferedDeltas: bufferedDeltas,
            isCompleted: false,
            isIncomplete: false,
            responseGeneration: responseGeneration
        )
        let cont = promoteContinuation
        promoteContinuation = nil
        cont?.resume(returning: .promoted(snapshot))
    }

    func hasStartedSpeculative() -> Bool { startedSpeculative }
}

private actor ControllableResponsesStreamDriver {
    struct RecordedRequest: Sendable {
        let bodyData: Data
        var bodyText: String { String(data: bodyData, encoding: .utf8) ?? "" }
    }

    private(set) var requests: [RecordedRequest] = []
    private var continuations: [Int: AsyncThrowingStream<Data, Error>.Continuation] = [:]

    func handle(_ request: URLRequest) -> ResponsesHTTPStreamResponse {
        let index = requests.count
        requests.append(RecordedRequest(bodyData: request.httpBody ?? Data()))
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            self.continuations[index] = continuation
        }
        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
    }

    func hasStream(at index: Int) -> Bool {
        continuations[index] != nil
    }

    func pushSSE(at index: Int, event: String, dataJSON: String) {
        guard let cont = continuations[index] else { return }
        let frame = "event: \(event)\ndata: \(dataJSON)\n\n"
        cont.yield(Data(frame.utf8))
    }

    func finishStream(at index: Int) {
        continuations.removeValue(forKey: index)?.finish()
    }

    func requestCount() -> Int { requests.count }

    func decodedInputTexts(at index: Int) throws -> [String] {
        guard index < requests.count else { return [] }
        let obj = try JSONSerialization.jsonObject(with: requests[index].bodyData, options: [])
        guard let dict = obj as? [String: Any], let input = dict["input"] as? [[String: Any]] else {
            return []
        }
        var texts: [String] = []
        for item in input {
            if let content = item["content"] as? [[String: Any]] {
                for part in content {
                    if let t = part["text"] as? String {
                        texts.append(t)
                    }
                }
            }
        }
        return texts
    }
}

private actor VersionedMockRealtimeTransport: RealtimeTransport {
    var isConnected = true
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var userTexts: [String] = []
    var cancelResponseCount = 0
    private let nextGen = SharedLockedBox<UInt64>(1)

    nonisolated func reserveResponseGeneration() -> UInt64? {
        var assigned: UInt64 = 0
        nextGen.mutate { val in
            assigned = val
            val &+= 1
        }
        return assigned
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async { cancelResponseCount += 1 }
}

private actor NoopTranscriptionTransport: AzureTranscriptionTransport {
    private var handler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        self.handler = handler
    }
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func commitAudioBuffer() async throws {}
    func clearAudioBuffer() async throws {}
}

// MARK: - VoiceSteeringTests

final class VoiceSteeringTests: XCTestCase {
    private func metrics(_ peak: Double) -> SpeechUtteranceMetrics {
        .init(peakRMS: peak, meanRMS: 0.02, speechDurationMs: 250, frameCount: 7)
    }

    // MARK: - Router Acoustic Admission & Soft Control Floor

    func testRouterAdmitsSoftControlPreservesActiveFloorAndFiltersFillers() {
        let router = VoiceRouter(policy: .init())
        for text in ["", "   ", "...", "嗯", "嗯嗯", "好的", "哦", "OK!", "yeah", "uh-huh", "嗯，好的。"] {
            guard case .ignore = router.route(text, metrics: nil, unacted: false) else {
                return XCTFail("Expected filler: \(text)")
            }
        }

        // Soft explicit control utterances (0.015 <= peakRMS < 0.024) are admitted for the LLM via `.steer`/`.merge`;
        // sub-0.015 far-field ghosts MUST still be ignored.
        for text in ["停", "别发", "不要", "别删", "先停一下", "stop!", "Cancel", "don't send", "forget it"] {
            XCTAssertEqual(router.route(text, metrics: metrics(0.020), unacted: true), .merge, "Soft control: \(text)")
            XCTAssertEqual(router.route(text, metrics: metrics(0.015), unacted: false), .steer, "Base-floor control: \(text)")
            guard case .ignore(let reason) = router.route(text, metrics: metrics(0.014), unacted: false) else {
                return XCTFail("Sub-floor ghost must be ignored: \(text)")
            }
            XCTAssertEqual(reason, "far_field_ghost", text)
        }

        // Ordinary updates still require activeTurnMinPeakRMS (0.024).
        guard case .ignore(let lowReason) = router.route("改成蓝色", metrics: metrics(0.020), unacted: false) else {
            return XCTFail("Expected low_energy_during_active_turn for soft non-command update")
        }
        XCTAssertEqual(lowReason, "low_energy_during_active_turn")
        XCTAssertEqual(router.route("改成蓝色", metrics: metrics(0.024), unacted: false), .steer)

        // Compound directives and normal instructions flow cleanly as `.merge` / `.steer`.
        for text in [
            "别发，改给玉林", "不对，打开 Chrome", "no, open Chrome instead",
            "不要太快", "don't go so fast", "cancel my meeting", "停止播放音乐",
            "then send a message", "不对，点右下角", "click the stop button", "改成蓝色"
        ] {
            XCTAssertEqual(router.route(text, metrics: nil, unacted: true), .merge, text)
            XCTAssertEqual(router.route(text, metrics: metrics(0.05), unacted: false), .steer, text)
        }
    }

    func testRouterLatencyForShortVoiceCommands() {
        let router = VoiceRouter(policy: .init())
        let near = metrics(0.05)
        let samples = ["别发了", "嗯嗯", "then send a message", "改成蓝色"]
        let start = ProcessInfo.processInfo.systemUptime
        var admitted = 0
        for _ in 0..<500 {
            for sample in samples where router.route(sample, metrics: near, unacted: false) == .steer { admitted += 1 }
        }
        let meanMicros = (ProcessInfo.processInfo.systemUptime - start) * 1e6 / Double(500 * samples.count)
        XCTAssertEqual(admitted, 1500)
        XCTAssertLessThan(meanMicros, 100)
    }

    func testInboxDeliveryIsSeparateFromUnactedFragmentsAndGenerationAcked() {
        var inbox = SteeringInbox()
        var fragments = UnactedVoiceFragmentBuffer()
        fragments.record(fragment: "not started", at: 1, now: 1)
        let a = SteeringInbox.Item(id: "a", text: "first")
        let b = SteeringInbox.Item(id: "b", text: "second")
        XCTAssertTrue(inbox.enqueue(a))
        fragments.clear()
        XCTAssertEqual(inbox.deliver(forGeneration: 10), [a])
        XCTAssertFalse(inbox.enqueue(a))
        XCTAssertTrue(inbox.deliver(forGeneration: 10).isEmpty)
        // Wrong generation cannot acknowledge in-flight delivery.
        XCTAssertNil(inbox.acknowledge(forGeneration: 9))
        XCTAssertFalse(inbox.isEmpty)
        XCTAssertTrue(inbox.enqueue(b))
        XCTAssertEqual(inbox.deliver(forGeneration: 11), [a, b], "A superseded delivery was not yet in model history")
        XCTAssertNil(inbox.acknowledge(forGeneration: 10))
        XCTAssertEqual(inbox.acknowledge(forGeneration: 11), "first\nsecond")
        XCTAssertFalse(inbox.enqueue(b))
        XCTAssertTrue(inbox.enqueue(.init(id: "c", text: "third")))
        XCTAssertEqual(inbox.deliver(forGeneration: 12).map(\.id), ["c"])
        XCTAssertTrue(fragments.isEmpty)
    }

    func testBarrierCoversAliasesChordsAndEmbeddedReturns() {
        for key in ["enter", "return", "cmd+return", "backspace", "cmd+backspace", "delete", "del", "forward_delete", "cmd+shift+d", "alt+s"] {
            XCTAssertTrue(VoiceCommitRisk.requiresBarrier(.init(kind: .press, keyToken: key)), key)
        }
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(.init(kind: .click)))
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(.init(kind: .confirm)))
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(.init(kind: .text, text: "draft\r\n")))
        XCTAssertFalse(VoiceCommitRisk.requiresBarrier(.init(kind: .text, text: "draft")))
        XCTAssertFalse(VoiceCommitRisk.requiresBarrier(.init(kind: .press, keyToken: "left")))
        XCTAssertFalse(VoiceCommitRisk.requiresBarrier(.init(kind: .release)))
    }

    // MARK: - Shared Session Builder

    private final class SteeringRunTestRouter: LocalDecisionPredicting, @unchecked Sendable {
        func warmUp() async {}
        func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
        func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
            VoiceRouterVerdict(decision: .run, probabilities: [.wait: 0.02, .chat: 0.02, .run: 0.96], latencyMs: 1.0)
        }
    }

    @MainActor
    private func start(
        _ transport: SharedMockRealtimeTransport,
        actions: SharedLockedBox<[String]>,
        captures: SharedLockedBox<[Bool]> = .init([]),
        frontmostPID: SharedLockedBox<pid_t> = .init(456),
        frontmostWindow: SharedLockedBox<CGWindowID> = .init(4321),
        activeDisplay: SharedLockedBox<CGDirectDisplayID> = .init(42),
        voiceHoldEnabled: Bool = true,
        pressHook: (@Sendable (String, Int) async -> Bool)? = nil,
        textHook: (@Sendable (String) async -> (ok: Bool, error: String?))? = nil
    ) async -> DesktopSession {
        _ = NSApplication.shared
        let frame = makeSharedSyntheticFrame()
        let state = AppState()
        state.isVoiceActive = true
        let session = DesktopSession(
            state: state,
            config: .init(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_VOICE_HOLD_ENABLED": voiceHoldEnabled ? "1" : "0",
            ]),
            realtime: transport,
            telemetry: .init(enabledOverride: false),
            environment: .init(
                captureFrame: { fresh in captures.mutate { $0.append(fresh) }; return frame },
                frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: frontmostPID.value) },
                clickAction: { _, _, _, _ in actions.mutate { $0.append("click") } },
                textAction: textHook ?? { text in actions.mutate { $0.append(text) }; return (true, nil) },
                pressKeysAction: pressHook ?? { key, _ in actions.mutate { $0.append(key) }; return true },
                postActionSleep: { _ in }
            ),
            voiceRouter: SteeringRunTestRouter()
        )
        session.frontmostWindowIDProviderForTesting = { (_: pid_t) in frontmostWindow.value }
        session.activeDisplayIDProviderForTesting = { activeDisplay.value }
        session.dispatchEventForTesting(.userTranscript("Open the editor", isFinal: true), telemetryUtteranceID: "initial")
        let started = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.responseCreated)
        return session
    }

    // MARK: - G2: Real VirtualInput.inputQueue Race + Non-Blocking withheldBeforeDispatch + MainActor Focus Revalidation

    func testG2InputQueueAtomicRevokeRaceAndZeroWorkerDeadlockOnHeldPermit() async {
        // Part A: Pause real VirtualInput.inputQueue right before ExecutionPermit.post(commit: true)
        // while revoke() fires -> zero HID events posted.
        let permit = ExecutionPermit()
        let gateEntered = expectation(description: "Blocker reached real VirtualInput.inputQueue")
        let gateRelease = DispatchSemaphore(value: 0)
        let posted = SharedLockedBox(false)

        let blocker = Task {
            await VirtualInput.performOffMain {
                gateEntered.fulfill()
                gateRelease.wait()
            }
        }
        await fulfillment(of: [gateEntered], timeout: 2)

        // Queue a commit operation behind the blocker on the real serial inputQueue.
        let commitWorker = Task {
            await ExecutionPermit.$current.withValue(permit) {
                await VirtualInput.performOffMain { () -> Result<Void, DesktopControlError> in
                    do {
                        try ExecutionPermit.post(commit: true) { posted.value = true }
                        return .success(())
                    } catch let err as DesktopControlError {
                        return .failure(err)
                    } catch {
                        return .failure(.executionFailed(error.localizedDescription))
                    }
                }
            }
        }

        permit.revoke()
        gateRelease.signal()
        _ = await blocker.value
        let revokeResult = await commitWorker.value
        XCTAssertFalse(posted.value, "Revoked permit must guarantee zero HID events posted")
        if case .failure(.userInputConflict) = revokeResult {
            // Expected atomic revocation.
        } else {
            XCTFail("Expected DesktopControlError.userInputConflict on revoked permit, got \(revokeResult)")
        }

        // Part B: When permit is `.held`, real VirtualInput.inputQueue MUST NOT block in NSCondition.wait().
        // It throws `.withheldBeforeDispatch` immediately so subsequent queue items run without deadlock!
        let heldPermit = ExecutionPermit()
        heldPermit.hold()
        let heldPosted = SharedLockedBox(false)
        let withheldResult = await ExecutionPermit.$current.withValue(heldPermit) {
            await VirtualInput.performOffMain { () -> Result<Void, DesktopControlError> in
                do {
                    try ExecutionPermit.post(commit: true) { heldPosted.value = true }
                    return .success(())
                } catch let err as DesktopControlError {
                    return .failure(err)
                } catch {
                    return .failure(.executionFailed(error.localizedDescription))
                }
            }
        }
        XCTAssertFalse(heldPosted.value)
        if case .failure(.withheldBeforeDispatch) = withheldResult {
            // Expected non-blocking withheld error.
        } else {
            XCTFail("Expected .failure(.withheldBeforeDispatch), got \(withheldResult)")
        }

        // Prove inputQueue is completely unblocked while `heldPermit` is STILL held.
        let probeRan = await VirtualInput.performOffMain { true }
        XCTAssertTrue(probeRan, "Shared serial VirtualInput.inputQueue must never stall while permit is held")
        XCTAssertTrue(heldPermit.isHeld)
        heldPermit.release()
    }

    @MainActor
    func testG2LateHoldThrowsWithheldBeforeDispatchThenRevalidatesFocusOnMainActor() async {
        // Case 1: Late hold arrives right as `press enter` hits CommandExecutor on real VirtualInput.inputQueue;
        // focus stays unchanged after `.speechDiscarded` -> MainActor awaits cleanly and retries Enter!
        do {
            let transport = SharedMockRealtimeTransport()
            let state = AppState()
            state.isVoiceActive = true
            let frame = makeSharedSyntheticFrame()
            let session = DesktopSession(
                state: state,
                config: .init(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_VOICE_HOLD_ENABLED": "1"]),
                realtime: transport,
                telemetry: .init(enabledOverride: false),
                environment: .init(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: 456) },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.commandExecutor.updateSettings(.init(postEvents: false))
            session.frontmostWindowIDProviderForTesting = { _ in 4321 }
            session.activeDisplayIDProviderForTesting = { 42 }

            var executedTools: [ToolExecutionRecord] = []
            session.onToolExecuted = { executedTools.append($0) }

            session.dispatchEventForTesting(.userTranscript("Submit form", isFinal: true), telemetryUtteranceID: "init")
            let started = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(started)
            session.dispatchEventForTesting(.responseCreated)

            // Pause real inputQueue so `press enter` passes MainActor `mayDispatch` while open,
            // then sees `.held` right inside `ExecutionPermit.post(commit: true)` on `inputQueue`.
            let blockerEntered = expectation(description: "Blocker on inputQueue")
            let blockerRelease = DispatchSemaphore(value: 0)
            let blocker = Task {
                await VirtualInput.performOffMain {
                    blockerEntered.fulfill()
                    blockerRelease.wait()
                }
            }
            await fulfillment(of: [blockerEntered], timeout: 2)

            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            let runnerStarted = await waitUntil { session.replyState.executingCommandKind == .press }
            XCTAssertTrue(runnerStarted)

            // Speech starts AFTER mayDispatch passed and BEFORE inputQueue executes postKey!
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "late-hold")
            XCTAssertTrue(session.executionPermit.isHeld)
            blockerRelease.signal()
            _ = await blocker.value

            // Give inputQueue time to throw `withheldBeforeDispatch` back to MainActor; Enter must NOT have completed yet.
            try? await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertTrue(executedTools.isEmpty, "Late hold must withhold Enter before dispatch without executing it")
            XCTAssertTrue(session.isCommandRunnerActive, "Runner must await permit asynchronously on MainActor")

            // Discard speech with focus UNCHANGED -> MainActor revalidates focus and retries Enter!
            session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "late-hold")
            let completed = await waitUntil { executedTools.count == 1 && !session.isCommandRunnerActive }
            XCTAssertTrue(completed, "Unchanged focus after late hold must retry and complete Enter cleanly")
            XCTAssertEqual(executedTools.first?.ok, true)
            XCTAssertEqual(session.effectLedger.confirmedExecutedDescriptions, ["press enter"])
        }

        // Case 2: Same late-hold race on real inputQueue, EXCEPT frontmost window changes during the hold ->
        // MainActor focus revalidation MUST refuse retry and cancel Enter cleanly!
        do {
            let transport = SharedMockRealtimeTransport()
            let state = AppState()
            state.isVoiceActive = true
            let frame = makeSharedSyntheticFrame()
            let windowID = SharedLockedBox<CGWindowID>(4321)
            let session = DesktopSession(
                state: state,
                config: .init(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_VOICE_HOLD_ENABLED": "1"]),
                realtime: transport,
                telemetry: .init(enabledOverride: false),
                environment: .init(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: 456) },
                    postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.commandExecutor.updateSettings(.init(postEvents: false))
            session.frontmostWindowIDProviderForTesting = { _ in windowID.value }
            session.activeDisplayIDProviderForTesting = { 42 }

            var executedTools: [ToolExecutionRecord] = []
            session.onToolExecuted = { executedTools.append($0) }

            session.dispatchEventForTesting(.userTranscript("Submit form", isFinal: true), telemetryUtteranceID: "init2")
            let started = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(started)
            session.dispatchEventForTesting(.responseCreated)

            let blockerEntered = expectation(description: "Blocker 2 on inputQueue")
            let blockerRelease = DispatchSemaphore(value: 0)
            let blocker = Task {
                await VirtualInput.performOffMain {
                    blockerEntered.fulfill()
                    blockerRelease.wait()
                }
            }
            await fulfillment(of: [blockerEntered], timeout: 2)

            session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
            let runnerStarted = await waitUntil { session.replyState.executingCommandKind == .press }
            XCTAssertTrue(runnerStarted)

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "late-hold-2")
            blockerRelease.signal()
            _ = await blocker.value
            try? await Task.sleep(nanoseconds: 60_000_000)

            // User switched window during speech hold!
            windowID.value = 9999
            session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "late-hold-2")

            let aborted = await waitUntil { !session.isCommandRunnerActive }
            XCTAssertTrue(aborted)
            XCTAssertTrue(executedTools.isEmpty, "Focus change during late hold must refuse to post Enter")
            XCTAssertTrue(session.replyState.abortedBatchOnError)
            XCTAssertTrue(session.replyState.errorDiagnostics.contains { $0.contains("Focus changed during speech") })
            XCTAssertTrue(session.effectLedger.confirmedExecutedDescriptions.isEmpty)
            XCTAssertEqual(session.effectLedger.cancelledDescriptions, ["press enter"])
        }
    }

    // MARK: - G6: Continuous Speech > 3.5s Never Auto-Authorizes Enter + Physical Double-Escape Stops Immediately

    @MainActor
    func testG6ContinuousSpeechOver3Point5sNeverAutoAuthorizesSendAndPhysicalInterruptStopsImmediately() async {
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let session = await start(transport, actions: actions)
        defer { session.interrupt(playCue: false) }

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "long-utt")
        session.dispatchEventForTesting(.assistantTextDelta("text draft\npress enter\n"))
        let parked = await waitUntil {
            actions.value == ["draft"] && session.replyState.executingCommandKind == .press
        }
        XCTAssertTrue(parked)
        XCTAssertTrue(session.executionPermit.isHeld)

        // User speaks continuously for > 3.5s with no Final yet: NO timeout may ever auto-authorize Enter!
        try? await Task.sleep(nanoseconds: 3_600_000_000)
        XCTAssertTrue(session.executionPermit.isHeld, "Hold must remain strictly active during continuous speech > 3.5s")
        XCTAssertEqual(actions.value, ["draft"], "No timeout may ever auto-authorize Send/Enter during continuous speech")

        // Physical Double-Escape stops immediately at 0ms and revokes Enter permanently!
        let permitBeforeEsc = session.executionPermit
        let t0 = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(session.handleDoubleEscape(), .interruptedActiveTurn)
        let escMs = (ProcessInfo.processInfo.systemUptime - t0) * 1_000
        XCTAssertTrue(permitBeforeEsc.isRevoked)
        XCTAssertLessThan(escMs, 40)
        let drained = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(drained)
        XCTAssertEqual(actions.value, ["draft"], "Enter must never post after physical Double-Escape")
        let reqCount = await transport.userTexts.count
        XCTAssertEqual(reqCount, 1)
    }

    // MARK: - P0-2 Negative Control: Uncorrelated Transcription Error Fails Closed Without Discarding Active Speech

    @MainActor
    func testUncorrelatedTranscriptionErrorFailsClosedWithoutAuthorizingEnterOrDiscardingLiveSpeech() async throws {
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let session = await start(transport, actions: actions)
        defer { session.interrupt(playCue: false) }

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "live-utt")
        session.dispatchEventForTesting(.assistantTextDelta("text draft\npress enter\n"))
        let parked = await waitUntil {
            actions.value == ["draft"] && session.replyState.executingCommandKind == .press
        }
        XCTAssertTrue(parked)
        let permit = session.executionPermit

        // Generic server transcription error with NO correlated utterance ID (`telemetryUtteranceID: nil`).
        session.dispatchEventForTesting(.error("Transcription error: transient server fault"), telemetryUtteranceID: nil)
        XCTAssertTrue(permit.isRevoked, "Uncorrelated error while holds exist must fail closed and revoke commit")
        let drained = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(drained)
        XCTAssertEqual(actions.value, ["draft"], "Uncorrelated transcription error must NEVER authorize Enter")

        // Live speech's UID MUST NOT have been marked `.resolved` / discarded: when its Final arrives, it runs!
        session.dispatchEventForTesting(
            .userTranscript("Open Calendar", isFinal: true, utteranceMetrics: metrics(0.06)),
            telemetryUtteranceID: "live-utt"
        )
        let accepted = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(accepted, "Active speech must not be discarded by an uncorrelated transcription error")
        let allTexts = await transport.userTexts
        let latest = try XCTUnwrap(allTexts.last)
        XCTAssertTrue(latest.text.contains("Open Calendar"))
    }

    // MARK: - PR-A x PR-C Cross-PR Negative Control: Typed .asrCommitTimedOut Barrier Isolation

    @MainActor
    func testASRCommitTimedOutFailsClosedOnlyForMatchingHeldUtterance() async {
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let session = await start(transport, actions: actions)
        defer { session.interrupt(playCue: false) }

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "utt-held")
        session.dispatchEventForTesting(.assistantTextDelta("text draft\npress enter\n"))
        let parked = await waitUntil {
            actions.value == ["draft"] && session.replyState.executingCommandKind == .press
        }
        XCTAssertTrue(parked)
        let permit = session.executionPermit

        // Unrelated older utterance timeout must NOT disturb the active held utterance or authorize Enter.
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "old-item", itemID: "old-item", connectionGeneration: 1),
            telemetryUtteranceID: "utt-unrelated"
        )
        XCTAssertTrue(permit.isHeld, "Unrelated .asrCommitTimedOut must not release or revoke current hold")
        XCTAssertEqual(actions.value, ["draft"])

        // Authoritative .asrCommitTimedOut for the matching held utterance MUST fail closed (revoke, never send Enter).
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "held-item", itemID: "held-item", connectionGeneration: 1),
            telemetryUtteranceID: "utt-held"
        )
        XCTAssertTrue(permit.isRevoked, "Matching .asrCommitTimedOut must fail closed and revoke commit permit")
        let drained = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(drained)
        XCTAssertEqual(actions.value, ["draft"], "Timed-out ASR commit must NEVER auto-authorize Enter")

        // Late stale Final for the timed-out utterance must stay ignored.
        session.dispatchEventForTesting(
            .userTranscript("Send now", isFinal: true, utteranceMetrics: metrics(0.06)),
            telemetryUtteranceID: "utt-held"
        )
        try? await Task.sleep(nanoseconds: 60_000_000)
        let sentCount = await transport.userTexts.count
        XCTAssertEqual(sentCount, 1)
    }

    // MARK: - P1-5: Partial Multi-Step Outcome Unknown Bucket & Atomic Hold Registration

    @MainActor
    func testInterruptedDoubleClickRecordsDispatchedOutcomeUnknownWithoutRetrying() async {
        let transport = SharedMockRealtimeTransport()
        let state = AppState()
        state.isVoiceActive = true
        let frame = makeSharedSyntheticFrame()
        let session = DesktopSession(
            state: state,
            config: .init(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: .init(enabledOverride: false),
            environment: .init(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: 456) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.commandExecutor.updateSettings(.init(postEvents: false))

        // Direct negative control on EffectLedger + CommandExecutor partial outcome.
        var ledger = EffectLedger()
        ledger.recordExecuted("text draft", isExternalAction: true, isVisualAction: false)
        ledger.recordDispatchedOutcomeUnknown("click left x2", isExternalAction: true, isVisualAction: false)
        ledger.recordFailed("text rejected", isExternalAction: true, isVisualAction: false)
        ledger.recordCancelled("press enter", isExternalAction: true, isVisualAction: false)
        XCTAssertEqual(ledger.confirmedExecutedDescriptions, ["text draft"])
        XCTAssertEqual(ledger.unknownOutcomeDescriptions, ["click left x2"])
        XCTAssertEqual(ledger.failedDescriptions, ["text rejected"])
        XCTAssertEqual(ledger.cancelledDescriptions, ["press enter"])
        XCTAssertTrue(ledger.summary.contains("Confirmed executed (1): text draft"))
        XCTAssertTrue(ledger.summary.contains("Dispatched outcome unknown"))
        XCTAssertTrue(ledger.summary.contains("click left x2"))
        XCTAssertTrue(ledger.summary.contains("Failed: text rejected"))
        XCTAssertTrue(ledger.summary.contains("Cancelled/unexecuted: 1 (press enter)"))

        // Atomic hold registration: hold key succeeds -> state immediately contains held key -> release clears it.
        let permit = ExecutionPermit()
        let held = try? await ExecutionPermit.$current.withValue(permit) {
            try await session.commandExecutor.execute(.init(kind: .hold, rawLine: "hold shift", keyToken: "shift"))
        }
        XCTAssertNotNil(held)
        XCTAssertEqual(session.commandExecutor.state.heldKeys.count, 1)
        let released = session.commandExecutor.releaseAllHeldInputs()
        XCTAssertEqual(released.releasedModifierCount, 1)
        XCTAssertTrue(session.commandExecutor.state.heldKeys.isEmpty)
    }

    // MARK: - Core Lifecycle Regression Tests

    @MainActor
    func testBenignDiscardFillerMuteStopAndEmptyFinalReleaseWaitingRunner() async {
        for mode in ["shortBurst", "farField", "cleared", "filler", "mute", "stopVoice", "empty"] {
            let actions = SharedLockedBox<[String]>([])
            let transport = SharedMockRealtimeTransport()
            let session = await start(transport, actions: actions)
            defer { session.interrupt(playCue: false) }
            let epoch = session.turnEpoch
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "new")
            session.dispatchEventForTesting(.assistantTextDelta("press left\ntext draft\npress enter\n"))
            let parked = await waitUntil { session.replyState.executingCommandKind == .press && actions.value.count >= 2 }
            XCTAssertTrue(parked, mode)
            XCTAssertEqual(actions.value, ["left", "draft"])
            session.dispatchEventForTesting(.userTranscript("send", isFinal: false), telemetryUtteranceID: "new")
            XCTAssertTrue(session.executionPermit.isHeld)
            switch mode {
            case "shortBurst": session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "new")
            case "farField": session.dispatchEventForTesting(.speechDiscarded(reason: .farField), telemetryUtteranceID: "new")
            case "cleared": session.dispatchEventForTesting(.speechDiscarded(reason: .cleared), telemetryUtteranceID: "new")
            case "filler": session.dispatchEventForTesting(.userTranscript("uh-huh", isFinal: true), telemetryUtteranceID: "new")
            case "mute": session.toggleMute()
            case "stopVoice": session.stopVoiceSession(triggerConsolidation: false, playCue: false)
            default: session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "new")
            }
            let released = await waitUntil { !session.isCommandRunnerActive }
            XCTAssertTrue(released, mode)
            XCTAssertEqual(actions.value, ["left", "draft", "enter"], mode)
            XCTAssertEqual(session.turnEpoch, epoch)
            let count = await transport.userTexts.count
            XCTAssertEqual(count, 1)
        }
    }

    // MARK: - Round-2 Synthesis Review Fixes (Codex + Grok 6 Negative Controls)

    @MainActor
    func testCodex4ASRFailuresFailClosedInsteadOfAuthorizingEnter() async throws {
        // 1. Direct DesktopSession barrier check across every ASR failure discard reason and correlated ASR error.
        let failureEvents: [(String, RealtimeEvent)] = [
            ("commitFailed", .speechDiscarded(reason: .commitFailed)),
            ("serverError", .speechDiscarded(reason: .serverError)),
            ("disconnected", .speechDiscarded(reason: .disconnected)),
            ("correlatedError", .error("Transcription error: [server_error] recognition failed")),
        ]
        for (label, failureEvent) in failureEvents {
            let actions = SharedLockedBox<[String]>([])
            let transport = SharedMockRealtimeTransport()
            let session = await start(transport, actions: actions)
            defer { session.interrupt(playCue: false) }

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "held-asr")
            session.dispatchEventForTesting(.assistantTextDelta("text draft\npress enter\n"))
            let parked = await waitUntil { actions.value == ["draft"] && session.replyState.executingCommandKind == .press }
            XCTAssertTrue(parked, label)
            let permit = session.executionPermit

            session.dispatchEventForTesting(failureEvent, telemetryUtteranceID: "held-asr")
            XCTAssertTrue(permit.isRevoked, "\(label) must fail closed and revoke commit permit")
            let drained = await waitUntil { !session.isCommandRunnerActive }
            XCTAssertTrue(drained, label)
            XCTAssertEqual(actions.value, ["draft"], "\(label) must NEVER authorize Enter")
        }

        // 2. Live AzureTranscriptionClient server recognition failure emits `.speechDiscarded(reason: .serverError)`
        //    (allowsCommitRelease == false), NOT a benign discard.
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: .init(vadConfiguration: .init(
                speechStartThreshold: 0.02, silenceDurationMs: 40, minSpeechMs: 80,
                minOnsetFrames: 1, minUtterancePeakRMS: 0.08
            ), idleDormancySeconds: 0),
            outboundSenderOverride: { _ in }
        )
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        let emitted = SharedLockedBox<[(AzureTranscriptionEvent, String?)]>([])
        await client.setContextualEventHandler { event, uid in
            emitted.mutate { $0.append((event, uid)) }
        }
        let near = Data(repeating: 0x10, count: 1920)
        let silence = Data(repeating: 0, count: 1920)
        await client.appendAudioPCM16(near)
        await client.appendAudioPCM16(near)
        await client.appendAudioPCM16(silence)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item-srv-fail"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item-srv-fail","error":{"code":"server_error","message":"boom"}}"#)

        let serverDiscardReasons: [SpeechDiscardReason] = emitted.value.compactMap { event, _ in
            if case .speechDiscarded(let reason) = event { return reason }
            return nil
        }
        XCTAssertEqual(serverDiscardReasons, [.serverError])
        XCTAssertFalse(try XCTUnwrap(serverDiscardReasons.first).allowsCommitRelease)
    }

    @MainActor
    func testCodex3FocusBaselineCapturedAtHoldOnsetCatchesDriftDuringSleepBeforeBarrier() async {
        // Test ALL 3 cases:
        // 1. Hold still active when sleep ends and `press enter` reaches barrier.
        // 2. Hold engaged during sleep, focus drifted during sleep, and hold released via benign discard before sleep ended.
        // 3. Hold engaged during sleep, focus drifted during sleep, and user muted (`releaseVoiceHolds`) while turn stayed active!
        for mode in ["releaseAfterBarrier", "discardDuringSleep", "muteDuringSleep"] {
            let transport = SharedMockRealtimeTransport()
            let actions = SharedLockedBox<[String]>([])
            let windowID = SharedLockedBox<CGWindowID>(4321)
            let sleepEntered = expectation(description: "Sleep entered (\(mode))")
            let sleepGate = SharedLockedBox<CheckedContinuation<Void, Never>?>(nil)

            let session = await start(transport, actions: actions, frontmostWindow: windowID)
            defer { session.interrupt(playCue: false) }
            session.commandExecutor.delegates.sleepWithModeAsync = { _, _ in
                sleepEntered.fulfill()
                await withCheckedContinuation { cont in sleepGate.value = cont }
                return nil
            }

            session.dispatchEventForTesting(.assistantTextDelta("sleep 500\npress enter\n"))
            await fulfillment(of: [sleepEntered], timeout: 2)

            // Speech starts DURING sleep while focus is still Window 4321 -> baseline captured at hold onset!
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "drift-utt")
            XCTAssertTrue(session.executionPermit.isHeld)

            // Focus drifts to Window 9999 DURING sleep BEFORE `press enter` ever reaches `mayDispatch`!
            windowID.value = 9999
            if mode == "discardDuringSleep" {
                session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "drift-utt")
            } else if mode == "muteDuringSleep" {
                session.toggleMute()
            }

            // Sleep finishes -> `press enter` reaches barrier.
            sleepGate.value?.resume()
            if mode == "releaseAfterBarrier" {
                let parkedOnPress = await waitUntil { session.replyState.executingCommandKind == .press }
                XCTAssertTrue(parkedOnPress)
                session.dispatchEventForTesting(.speechDiscarded(reason: .shortBurst), telemetryUtteranceID: "drift-utt")
            }

            let aborted = await waitUntil { !session.isCommandRunnerActive }
            XCTAssertTrue(aborted)
            XCTAssertTrue(actions.value.isEmpty, "Focus drift during sleep before barrier must block Enter (mode=\(mode))")
            XCTAssertTrue(session.replyState.abortedBatchOnError)
            XCTAssertTrue(session.replyState.errorDiagnostics.contains { $0.contains("Focus changed during speech") })
        }
    }

    func testCodex5EffectLedgerIsolatesCancelledBucketFromConfirmedAndUnknownReceipts() {
        // 24+ cancelled commands must NEVER evict confirmedExecuted or dispatchedOutcomeUnknown receipts.
        var ledger = EffectLedger()
        ledger.recordExecuted("text draft", isExternalAction: true, isVisualAction: false)
        ledger.recordDispatchedOutcomeUnknown("click left x2", isExternalAction: true, isVisualAction: false)
        for i in 1...30 {
            ledger.recordCancelled("press step_\(i)", isExternalAction: true, isVisualAction: false)
        }
        XCTAssertEqual(ledger.confirmedExecutedDescriptions, ["text draft"])
        XCTAssertEqual(ledger.unknownOutcomeDescriptions, ["click left x2"])
        XCTAssertEqual(ledger.cancelledCount, 30)
        XCTAssertTrue(ledger.hasExternalSideEffect)
        XCTAssertTrue(ledger.summary.contains("Confirmed executed (1): text draft"), ledger.summary)
        XCTAssertTrue(ledger.summary.contains("click left x2"), ledger.summary)
        XCTAssertTrue(ledger.summary.contains("Cancelled/unexecuted: 30"), ledger.summary)
    }

    @MainActor
    func testCodex6ASRCommitTimedOutOnOlderHoldFailsClosedWithoutResolvingYoungerUtterance() async throws {
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let session = await start(transport, actions: actions)
        defer { session.interrupt(playCue: false) }

        // Turn 1 holds `press enter` while BOTH older uA and younger uB are in `voiceHolds`.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "uA")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "uA")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "uB")
        session.dispatchEventForTesting(.assistantTextDelta("text draft\npress enter\n"))
        let parked = await waitUntil { actions.value == ["draft"] && session.replyState.executingCommandKind == .press }
        XCTAssertTrue(parked)
        let permit = session.executionPermit

        // Older uA hits its 3s PR-A ASR commit deadline -> fails closed on Turn 1 WITHOUT marking uB resolved!
        session.dispatchEventForTesting(
            .asrCommitTimedOut(utteranceID: "item-uA", itemID: "item-uA", connectionGeneration: 1),
            telemetryUtteranceID: "uA"
        )
        XCTAssertTrue(permit.isRevoked)
        let drained = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(drained)
        XCTAssertEqual(actions.value, ["draft"], "Timed-out uA must fail closed and never authorize Enter")

        // Stale Final for uA stays dropped.
        session.dispatchEventForTesting(
            .userTranscript("Stale A", isFinal: true, utteranceMetrics: metrics(0.06)),
            telemetryUtteranceID: "uA"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterStaleA = await transport.userTexts.count
        XCTAssertEqual(countAfterStaleA, 1)

        // Replacement turn starting while younger uB is STILL speaking MUST inherit uB's surviving hold
        // and keep `press enter` blocked!
        session.submitTextPrompt("Replacement task")
        let replacementSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(replacementSent)
        XCTAssertTrue(session.executionPermit.isHeld, "Younger uB's surviving hold must stay armed on a replacement turn")
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        let parkedReplacement = await waitUntil { session.replyState.executingCommandKind == .press }
        XCTAssertTrue(parkedReplacement)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(actions.value, ["draft"], "Replacement turn's Enter must stay blocked while surviving uB is still speaking")

        // Younger uB's valid Final MUST NOT have been marked `.resolved` and updates ActiveGoal cleanly!
        session.dispatchEventForTesting(
            .userTranscript("打开 Chrome", isFinal: true, utteranceMetrics: metrics(0.06)),
            telemetryUtteranceID: "uB"
        )
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.responseDone)
        let ranB = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(ranB, "Timing out older uA must NEVER mark younger unrelated uB resolved or drop uB's Final")
        let textsUB = await transport.userTexts
        let sentB = try XCTUnwrap(textsUB.last)
        XCTAssertTrue(sentB.text.contains("打开 Chrome"), sentB.text)
    }

    @MainActor
    func testMissingFinalCannotSendOrDeadlock() async {
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let session = await start(transport, actions: actions)
        session.speechStoppedFinalTimeoutSeconds = 0.05
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "missing")
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "missing")
        let drained = await waitUntil { session.executionPermit.isRevoked && !session.isCommandRunnerActive }
        XCTAssertTrue(drained)
        session.dispatchEventForTesting(.userTranscript("Send now", isFinal: true), telemetryUtteranceID: "missing")
        let sent = await transport.userTexts.count
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(actions.value.isEmpty)
    }

    @MainActor
    func testFailedStepIsNotConfirmedAndDrainedGoalUpdateIsNotReplayed() async throws {
        let transport = SharedMockRealtimeTransport()
        let session = await start(transport, actions: .init([]), textHook: { _ in (false, "Input unavailable") })
        defer { session.interrupt(playCue: false) }
        session.dispatchEventForTesting(.assistantTextDelta("press left\ntext rejected\npress enter\n"))
        let failed = await waitUntil { session.replyState.abortedBatchOnError && !session.isCommandRunnerActive }
        XCTAssertTrue(failed)
        session.dispatchEventForTesting(.userTranscript("Use a different field", isFinal: true), telemetryUtteranceID: "field")
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.responseDone)
        let sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(sent)
        let header = await transport.userTexts.last?.text ?? ""
        XCTAssertTrue(header.contains("[EffectLedger]"), header)
        XCTAssertTrue(header.contains("press left -> succeeded"), header)
        XCTAssertTrue(header.contains("text rejected -> failed"), header)
        XCTAssertTrue(header.contains(EffectLedger.continuationLedgerNote), header)
        XCTAssertTrue(header.contains("Use a different field"), header)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press right\n"))
        session.dispatchEventForTesting(.responseDone)
        let continued = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(continued)
        let next = await transport.userTexts.last?.text ?? ""
        XCTAssertFalse(next.contains("Use a different field"))
    }

    // MARK: - 4-State CommandReceipt & EffectLedger Tier-2 Renderer

    func testEffectLedgerFourStateCommandReceiptsAccountingAndTier2Rendering() {
        var ledger = EffectLedger()
        XCTAssertEqual(ledger.renderCommandReceiptsSummary(), "")
        XCTAssertFalse(ledger.hasExternalSideEffect)
        XCTAssertFalse(ledger.hasConfirmedExternalExecution)

        let r1 = ledger.recordReceipt(
            kind: "move 328,571",
            status: .succeeded,
            postedEvents: 1,
            deliveredUTF16Units: 0,
            isExternalAction: true,
            isVisualAction: false
        )
        let r2 = ledger.recordReceipt(
            kind: "text",
            status: .interrupted,
            postedEvents: 0,
            deliveredUTF16Units: 2,
            isExternalAction: true,
            isVisualAction: false
        )
        let r3 = ledger.recordReceipt(
            kind: "press enter",
            status: .skipped,
            postedEvents: 0,
            deliveredUTF16Units: 0,
            isExternalAction: true,
            isVisualAction: false
        )
        let r4 = ledger.recordReceipt(
            kind: "hotkey spotlight",
            status: .failed,
            postedEvents: 0,
            deliveredUTF16Units: 0,
            detail: "disabled",
            isExternalAction: true,
            isVisualAction: false
        )

        XCTAssertEqual(r1?.commandID, "#1")
        XCTAssertEqual(r2?.commandID, "#2")
        XCTAssertEqual(r3?.commandID, "#3")
        XCTAssertEqual(r4?.commandID, "#4")
        XCTAssertEqual(ledger.receipts.map(\.status), [.succeeded, .interrupted, .skipped, .failed])
        XCTAssertEqual(ledger.confirmedCount, 1)
        XCTAssertEqual(ledger.cancelledCount, 1)
        XCTAssertTrue(ledger.hasExternalSideEffect)
        XCTAssertFalse(
            ledger.hasConfirmedExternalExecution,
            "Interrupted external command must keep hasConfirmedExternalExecution == false"
        )

        let rendered = ledger.renderCommandReceiptsSummary()
        XCTAssertEqual(
            rendered,
            [
                "#1 move 328,571 -> succeeded (1 event)",
                "#2 text -> interrupted (delivered 2 utf16 units)",
                "#3 press enter -> skipped",
                "#4 hotkey spotlight -> failed (disabled)",
                "Earlier commands may already have taken effect. Use this picture to decide what to do next. Do not repeat those actions blindly.",
            ].joined(separator: "\n")
        )
    }

    func testEffectLedgerHonestNoteAndUnknownOutcomeMappingInvariants() {
        // 1. Clean succeeded/failed/skipped receipts NEVER append the interrupted honest note.
        var cleanLedger = EffectLedger()
        cleanLedger.recordReceipt(kind: "click 100,200", status: .succeeded, postedEvents: 3)
        cleanLedger.recordReceipt(kind: "text a", status: .succeeded, postedEvents: 2, deliveredUTF16Units: 1)
        cleanLedger.recordReceipt(kind: "press tab", status: .failed, detail: "secure input")
        cleanLedger.recordReceipt(kind: "press enter", status: .skipped)
        XCTAssertTrue(cleanLedger.hasExternalSideEffect)
        XCTAssertTrue(cleanLedger.hasConfirmedExternalExecution)
        let cleanRendered = cleanLedger.renderCommandReceiptsSummary()
        XCTAssertTrue(cleanRendered.contains("#1 click 100,200 -> succeeded (3 events)"))
        XCTAssertTrue(cleanRendered.contains("#2 text a -> succeeded (2 events, delivered 1 utf16 unit)"))
        XCTAssertTrue(cleanRendered.contains("#3 press tab -> failed (secure input)"))
        XCTAssertTrue(cleanRendered.contains("#4 press enter -> skipped"))
        XCTAssertFalse(
            cleanRendered.contains(EffectLedger.interruptedHonestNote),
            "Clean ledger with no interrupted dispatched output must NOT append honest note"
        )

        // 2. Interrupted receipt with 0 postedEvents and 0 deliveredUTF16Units does NOT append honest note
        //    and does NOT trip hasExternalSideEffect.
        var zeroOutputInterrupted = EffectLedger()
        zeroOutputInterrupted.recordReceipt(
            kind: "press enter",
            status: .interrupted,
            postedEvents: 0,
            deliveredUTF16Units: 0,
            isExternalAction: true,
            isVisualAction: false
        )
        XCTAssertFalse(zeroOutputInterrupted.hasExternalSideEffect)
        XCTAssertFalse(zeroOutputInterrupted.hasConfirmedExternalExecution)
        XCTAssertFalse(zeroOutputInterrupted.renderCommandReceiptsSummary().contains(EffectLedger.interruptedHonestNote))

        // 3. Legacy `recordUnknownOutcome` & `recordDispatchedOutcomeUnknown` map cleanly onto
        //    `.interrupted` with `postedEvents >= 1` -> sets `hasExternalSideEffect == true`,
        //    `hasConfirmedExternalExecution == false`, and appends the honest note!
        var legacyUnknown = EffectLedger()
        legacyUnknown.recordUnknownOutcome("click dock", isExternalAction: true, isVisualAction: false)
        XCTAssertEqual(legacyUnknown.receipts.count, 1)
        XCTAssertEqual(legacyUnknown.receipts[0].status, .interrupted)
        XCTAssertGreaterThanOrEqual(legacyUnknown.receipts[0].postedEvents, 1)
        XCTAssertEqual(legacyUnknown.unknownOutcomeDescriptions, ["click dock"])
        XCTAssertTrue(legacyUnknown.hasExternalSideEffect)
        XCTAssertFalse(legacyUnknown.hasConfirmedExternalExecution)
        let unknownRendered = legacyUnknown.renderCommandReceiptsSummary()
        XCTAssertTrue(unknownRendered.contains("#1 click dock -> interrupted (1 event)"))
        XCTAssertTrue(unknownRendered.contains(EffectLedger.interruptedHonestNote))

        // 4. 4-state invariant: `.failed` with postedEvents > 0 OR deliveredUTF16Units > 0 MUST
        //    normalize to `.interrupted` in both `recordReceipt` and `record(_:)` so partial
        //    external side effects can never bypass `hasExternalSideEffect` no-replay protection.
        var normalizedLedger = EffectLedger()
        let rPosted = normalizedLedger.recordReceipt(
            kind: "press enter",
            status: .failed,
            postedEvents: 1,
            deliveredUTF16Units: 0,
            detail: "mid-dispatch fail"
        )
        XCTAssertEqual(rPosted?.status, .interrupted)
        XCTAssertEqual(rPosted?.postedEvents, 1)
        normalizedLedger.record(
            CommandReceipt(
                commandID: "#2",
                kind: "text hello",
                status: .failed,
                postedEvents: 0,
                deliveredUTF16Units: 3,
                detail: "focus drift after 3/5"
            )
        )
        XCTAssertEqual(normalizedLedger.receipts.count, 2)
        XCTAssertEqual(normalizedLedger.receipts[0].status, .interrupted)
        XCTAssertEqual(normalizedLedger.receipts[1].status, .interrupted)
        XCTAssertEqual(normalizedLedger.receipts[1].deliveredUTF16Units, 3)
        XCTAssertTrue(normalizedLedger.hasExternalSideEffect)
        XCTAssertFalse(normalizedLedger.hasConfirmedExternalExecution)
        XCTAssertTrue(normalizedLedger.failedDescriptions.isEmpty)
        XCTAssertTrue(normalizedLedger.renderCommandReceiptsSummary().contains(EffectLedger.interruptedHonestNote))
    }
}
