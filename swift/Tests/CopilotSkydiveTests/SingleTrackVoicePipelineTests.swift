import AppKit
import CoreGraphics
import Foundation
import os
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Single-Track Test Doubles

private final class ScriptedVoiceRouter: LocalDecisionPredicting, @unchecked Sendable {
    private let lock = NSLock()
    private var _inputs: [VoiceRouterInput] = []
    private let handler: @Sendable (VoiceRouterInput) async -> VoiceRouterVerdict

    init(_ handler: @escaping @Sendable (VoiceRouterInput) async -> VoiceRouterVerdict) {
        self.handler = handler
    }

    var recordedInputs: [VoiceRouterInput] {
        lock.withLock { _inputs }
    }

    func warmUp() async {}
    func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }

    func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
        lock.withLock { _inputs.append(input) }
        return await handler(input)
    }
}

final class SingleTrackVoicePipelineTests: XCTestCase {

    // MARK: - Shared Helpers

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.singletrack.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeFrame(
        displayID: CGDirectDisplayID = 701,
        width: Int = 1280,
        height: Int = 720,
        capturedAtMonotonic: TimeInterval = 500.0
    ) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.12, green: 0.15, blue: 0.20, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: Double(width * 2),
            screenHeight: Double(height * 2),
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 42, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent(),
            capturedAtMonotonic: capturedAtMonotonic
        )
    }

    private func makeVoicedPCM24k(durationMs: Int, targetRMS: Double = 0.08) -> Data {
        let sampleRate = 24_000
        let sampleCount = (sampleRate * durationMs) / 1000
        let peak = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            // Syllable-modulated speech-like waveform so dynamic SNR + DRR proxy stay near-field.
            let env = 0.35 + 0.65 * abs(sin(2.0 * Double.pi * 4.0 * Double(i) / Double(sampleRate)))
            let tone = sin(2.0 * Double.pi * 280.0 * Double(i) / Double(sampleRate))
                + 0.4 * sin(2.0 * Double.pi * 1100.0 * Double(i) / Double(sampleRate))
            let val = max(-1.0, min(1.0, (peak / 1.4) * env * tone))
            var sample = Int16(clamping: Int((val * 32768.0).rounded())).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeUnitEmbedding(axis: Int) -> [Float] {
        var v = [Float](repeating: 0.0, count: SpeakerEmbeddingMath.embeddingDimension)
        v[axis % v.count] = 1.0
        return v
    }

    private func readEvents(at url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").compactMap { line in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }

    private func makeIsolatedPhysicalMonitor() -> PhysicalInputMonitor {
        let probe = PhysicalInputMonitor.HardwareHoldProbe(
            isMouseButtonDown: { _ in false },
            isKeyDown: { _ in false },
            modifierFlags: { [] }
        )
        return PhysicalInputMonitor(hardwareHoldProbe: probe)
    }

    private func nearFieldMetrics(peak: Double = 0.06, durationMs: Double = 900.0) -> SpeechUtteranceMetrics {
        SpeechUtteranceMetrics(peakRMS: peak, meanRMS: peak * 0.6, speechDurationMs: durationMs, frameCount: max(1, Int((durationMs / 40.0).rounded())))
    }

    // MARK: - 1. All 5 Router Outcomes Across idle, running, confirm_pending + Clean Single-Track Telemetry (#186)

    @MainActor
    func testAllFiveRouterDecisionsAcrossIdleRunningAndConfirmPendingWithCleanTelemetry() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-single-track-5x3-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_TELEMETRY_KEEP_TEXT": "1",
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL, asyncIOOverride: false)
        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        var nowMono: TimeInterval = 1_000.0

        let router = ScriptedVoiceRouter { input in
            switch (input.state, input.text) {
            case (.idle, let t) where t.contains("帮我打"):
                return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.92, .run: 0.05], latencyMs: 18.2)
            case (.idle, let t) where t.contains("今天天气不错"):
                return VoiceRouterVerdict(decision: .ambient, probabilities: [.ambient: 0.94], latencyMs: 19.5)
            case (.idle, let t) where t.contains("打开日历"):
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.97], latencyMs: 21.0)
            case (.running, let t) where t.contains("等等再"):
                return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.88], latencyMs: 16.4)
            case (.running, let t) where t.contains("旁边聊两句"):
                return VoiceRouterVerdict(decision: .ambient, probabilities: [.ambient: 0.91], latencyMs: 17.1)
            case (.running, let t) where t.contains("改成打开 Safari"):
                return VoiceRouterVerdict(decision: .redirect, probabilities: [.redirect: 0.95], latencyMs: 22.3)
            case (.confirmPending, let t) where t.contains("确认一下"):
                return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.85], latencyMs: 15.0)
            case (.confirmPending, let t) where t.contains("先不管"):
                return VoiceRouterVerdict(decision: .ambient, probabilities: [.ambient: 0.90], latencyMs: 15.5)
            case (.confirmPending, let t) where t.contains("确认"):
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.96], latencyMs: 18.0)
            default:
                return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.9], latencyMs: 10.0)
            }
        }

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 101) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 1010 }
        session.monotonicNowProvider = { nowMono }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // --- IDLE: .wait stays in TranscriptFeed with 0 LLM requests ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_idle_wait")
        session.dispatchEventForTesting(.userTranscript("帮我打", isFinal: false), telemetryUtteranceID: "u_idle_wait")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.transcriptFeed.text, "帮我打")
        let countAfterWait = await transport.userTexts.count
        XCTAssertEqual(countAfterWait, 0)

        // --- IDLE: .ambient pops out of TranscriptFeed into RouterRecentAmbientBuffer with 0 LLM requests ---
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_idle_wait")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_idle_amb")
        session.dispatchEventForTesting(.userTranscript("今天天气不错", isFinal: true), telemetryUtteranceID: "u_idle_amb")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertTrue(session.transcriptFeed.isEmpty)
        XCTAssertEqual(session.routerRecentAmbientBuffer.activeCount(at: nowMono), 1)
        let countAfterIdleAmb = await transport.userTexts.count
        XCTAssertEqual(countAfterIdleAmb, 0)

        // --- IDLE: .run dispatches to Terra with [Recent ambient] in Tier-2 ---
        nowMono += 2.0
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_idle_run")
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true), telemetryUtteranceID: "u_idle_run")
        let runSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(runSent)
        let rawFirstMsg = await transport.userTexts.first?.text
        let firstMsg = try XCTUnwrap(rawFirstMsg)
        XCTAssertTrue(firstMsg.contains("打开日历"))
        XCTAssertTrue(firstMsg.contains("[Recent ambient]"))
        XCTAssertTrue(firstMsg.contains("今天天气不错"))

        // --- RUNNING: .wait and .ambient NEVER disturb in-flight turn ---
        session.dispatchEventForTesting(.responseCreated)
        let runningEpoch = session.turnEpoch
        session.dispatchEventForTesting(.userTranscript("等等再", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_run_wait")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.turnEpoch, runningEpoch)
        XCTAssertEqual(session.transcriptFeed.text, "等等再")

        session.dispatchEventForTesting(.userTranscript("旁边聊两句", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_run_amb")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.turnEpoch, runningEpoch)
        let cancelsBeforeRedirect = await transport.cancelResponseCount
        XCTAssertEqual(cancelsBeforeRedirect, 0)

        // --- RUNNING: .redirect bumps epoch, cancels SSE, immediately dispatches new goal ---
        session.dispatchEventForTesting(.userTranscript("改成打开 Safari", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_run_redir")
        let redirSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(redirSent)
        XCTAssertEqual(session.turnEpoch, runningEpoch + 1)
        let cancelsAfterRedirect = await transport.cancelResponseCount
        XCTAssertGreaterThanOrEqual(cancelsAfterRedirect, 1)
        let rawRedirMsg1 = await transport.userTexts.last?.text
        let redirMsg = try XCTUnwrap(rawRedirMsg1)
        XCTAssertTrue(redirMsg.contains("改成打开 Safari"))

        // --- CONFIRM_PENDING: .wait and .ambient leave Confirm Gate untouched; Final .run approves ---
        let review = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 300, y: 300),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            actionSummary: "Confirm action",
            targetBundleID: "com.apple.finder",
            targetWindowID: 1010,
            nowMonotonic: nowMono
        )
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_conf_1")
        session.dispatchEventForTesting(.userTranscript("确认一下", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_conf_1")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review.id as UUID?)

        session.dispatchEventForTesting(.userTranscript("先不管", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_conf_amb")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review.id as UUID?)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_conf_approve")
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_conf_approve")
        let approved = await waitUntil { session.appSession.latestReviewOutcome?.reviewID == review.id }
        XCTAssertTrue(approved)
        if case .approved(let source) = session.appSession.latestReviewOutcome?.resolution {
            XCTAssertEqual(source, "final_voice")
        } else {
            XCTFail("Expected final_voice approval, got \(String(describing: session.appSession.latestReviewOutcome?.resolution))")
        }

        // --- Clean single-track telemetry verification (Fixes #186) ---
        telemetry.flush()
        let events = try readEvents(at: eventsURL)
        let routerEvents = events.filter { ($0["name"] as? String) == "voice.router_decision" }
        XCTAssertGreaterThanOrEqual(routerEvents.count, 8)
        for ev in routerEvents {
            XCTAssertNotNil(ev["decision"] as? String)
            XCTAssertNotNil(ev["state"] as? String)
            XCTAssertNotNil(ev["speech_confirmed"] as? Bool)
            XCTAssertNotNil(ev["live_speaker"] as? String)
            XCTAssertNotNil(ev["latency_ms"] as? Double)
        }
        // Zero stale dual-rail telemetry events!
        XCTAssertTrue(events.filter { ($0["name"] as? String) == "voice.speculative_promoted" }.isEmpty)
        XCTAssertTrue(events.filter { ($0["name"] as? String) == "voice.early_turn_final_handoff" }.isEmpty)
        XCTAssertTrue(events.filter { $0["head_start_ms"] != nil }.isEmpty)
    }

    // MARK: - 2. Issue #183 Regression: Side-Remark Mid-Turn Routes .ambient & Never Aborts Active Teams Goal

    @MainActor
    func testIssue183NonCommandSideRemarkMidTurnRoutesAmbientNeverAbortsAndSurfacesInNextRun() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let executedActions = SharedLockedBox<[String]>([])
        var nowMono: TimeInterval = 2_000.0

        let router = ScriptedVoiceRouter { input in
            if input.text.contains("他也不是很稳定啊") {
                return VoiceRouterVerdict(
                    decision: .ambient,
                    probabilities: [.ambient: 0.93, .wait: 0.04, .run: 0.02, .redirect: 0.005, .stop: 0.005],
                    latencyMs: 22.8
                )
            }
            return VoiceRouterVerdict(
                decision: .run,
                probabilities: [.run: 0.97],
                latencyMs: 20.1
            )
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_KV_WARMUP": "0",
                "SKYDIVE_VOICE_HOLD_ENABLED": "1",
            ]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 303) },
                clickAction: { _, _, _, _ in executedActions.mutate { $0.append("click") } },
                textAction: { text in executedActions.mutate { $0.append("text:\(text)") }; return (true, nil) },
                pressKeysAction: { key, _ in executedActions.mutate { $0.append("press:\(key)") }; return true },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.monotonicNowProvider = { nowMono }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Turn 1: User asks to send a Teams message to Xinran.
        let teamsGoal = "打开 teams 给欣然发一条消息说说到了"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript(teamsGoal, isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u002")
        let req1Sent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(req1Sent)
        let activeEpoch = session.turnEpoch

        // Round 1 clicks Teams Dock and enters Round 2 in-flight.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\n"))
        session.dispatchEventForTesting(.responseDone)
        let req2Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(req2Sent)
        session.dispatchEventForTesting(.responseCreated)

        // Mid-turn side-remark `u003`: "他也不是很稳定啊" arrives while Round 2 is in-flight!
        nowMono += 2.0
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u003")
        session.dispatchEventForTesting(.userTranscript("他也不是很稳定啊", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u003")
        await session.awaitVoiceRouterDrainForTesting()

        // MUST NOT abort, cancel, rollback, bump epoch, or overwrite activeGoal!
        XCTAssertEqual(session.turnEpoch, activeEpoch, "Side-remark routed .ambient must NEVER bump turnEpoch")
        XCTAssertEqual(session.singleTrackPlan.activeGoal, teamsGoal, "Active Teams goal must stay 100% intact")
        XCTAssertFalse(session.yieldingToSteering, "Ambient side-remark must NEVER trigger voice_steering")
        let cancelCount = await transport.cancelResponseCount
        XCTAssertEqual(cancelCount, 0, "In-flight SSE stream must NOT be cancelled by .ambient")
        let reqCountMidTurn = await transport.userTexts.count
        XCTAssertEqual(reqCountMidTurn, 2, "Must NOT send a steering rollback request for ambient remark")
        XCTAssertEqual(session.routerRecentAmbientBuffer.activeCount(at: nowMono), 1)
        XCTAssertEqual(session.routerRecentAmbientBuffer.snapshot(at: nowMono).first?.text, "他也不是很稳定啊")

        // Round 2 completes typing & sending the Teams message undisturbed!
        session.dispatchEventForTesting(.assistantTextDelta("text 到了\npress enter\nstop\n"))
        session.dispatchEventForTesting(.responseDone)
        let completedTeams = await waitUntil { executedActions.value.contains("press:enter") && state.phase == .listening }
        XCTAssertTrue(completedTeams, "Teams message must finish sending cleanly after ambient side-remark")
        XCTAssertEqual(executedActions.value, ["click", "text:到了", "press:enter"])

        // Next `.run` surfaces `[Recent ambient]` in Tier-2 user message while keeping Tier-1 immutable.
        let tier1Before = SkydiveSystemPrompt.buildSessionPrompt()
        nowMono += 3.0
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u004")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u004")
        let req3Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(req3Sent)
        let rawNextMsg = await transport.userTexts.last?.text
        let nextMsg = try XCTUnwrap(rawNextMsg)
        XCTAssertTrue(nextMsg.contains("[Recent ambient]"), "Next .run must surface bounded [Recent ambient]:\n\(nextMsg)")
        XCTAssertTrue(nextMsg.contains("他也不是很稳定啊"))
        XCTAssertTrue(nextMsg.contains("打开计算器"))
        XCTAssertEqual(SkydiveSystemPrompt.buildSessionPrompt(), tier1Before, "Tier-1 system prompt must stay byte-immutable")
    }

    // MARK: - 3. Zero-Partial Final-Only Short Utterance (4.9% Case)

    @MainActor
    func testZeroPartialFinalOnlyShortUtteranceFlowsThroughUnifiedTranscriptFeedAndDispatches() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let router = ScriptedVoiceRouter { input in
            XCTAssertTrue(input.speechConfirmed, "Final-only short utterance must flip speechConfirmed=true")
            XCTAssertEqual(input.state, .idle)
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.99], latencyMs: 12.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame }, postActionSleep: { _ in }),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Zero partials emitted: straight speechStarted -> speechStopped -> Final "上"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_short_final")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_short_final")
        session.dispatchEventForTesting(.userTranscript("上", isFinal: true, utteranceMetrics: nearFieldMetrics(durationMs: 220)), telemetryUtteranceID: "u_short_final")

        let dispatched = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(dispatched, "Zero-partial Final-only short utterance must dispatch cleanly")
        XCTAssertEqual(router.recordedInputs.count, 1)
        XCTAssertEqual(router.recordedInputs[0].text, "上")
        XCTAssertTrue(router.recordedInputs[0].speechConfirmed)
        let rawShortSent = await transport.userTexts.first?.text
        let sent = try XCTUnwrap(rawShortSent)
        XCTAssertTrue(sent.contains("User request:\n上"))
    }

    // MARK: - 4. `.stop` (0ms Breaker, 0 Cloud Calls, Lazy 4-State Ledger Sync) vs `.redirect` (0ms Fuse + Immediate Dispatch)

    @MainActor
    func testStopSendsZeroCloudRequestsAndLazilySyncsFourStateLedgerOnNextRunWhileRedirectDispatchesImmediately() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let releaseGate = SharedLockedBox<CheckedContinuation<Void, Never>?>(nil)

        let router = ScriptedVoiceRouter { input in
            if input.text.contains("换成打开备忘录") {
                return VoiceRouterVerdict(decision: .redirect, probabilities: [.redirect: 0.96], latencyMs: 14.0)
            }
            if input.text.contains("先停下") {
                return VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 0.95], latencyMs: 12.0)
            }
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.98], latencyMs: 13.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 404) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        session.executeCommandOverrideForTesting = { (cmd: SkydiveAppEvent.Command) in
            if cmd.kind == .click {
                return DesktopInput.CompletedCommand(command: cmd, summary: "Clicked", postedEvents: 3, deliveredUTF16Units: 0)
            }
            if cmd.kind == .text {
                await withCheckedContinuation { cont in releaseGate.value = cont }
                return DesktopInput.CompletedCommand(command: cmd, summary: "Typed", postedEvents: 4, deliveredUTF16Units: 5)
            }
            return DesktopInput.CompletedCommand(command: cmd, summary: "ok", postedEvents: 1)
        }
        state.isVoiceActive = true
        state.phase = .listening

        // --- Part A: `.stop` while running ---
        session.dispatchEventForTesting(.userTranscript("打开 Notes 写一句你好", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_s1")
        let req1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(req1)
        let epoch1 = session.turnEpoch

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext hello\npress enter\n"))
        let parkedInText = await waitUntil { releaseGate.value != nil }
        XCTAssertTrue(parkedInText)

        // `.stop` fires -> 0ms breaker revokes permit, bumps epoch, marks queued `press enter` as `.skipped`,
        // sends 0 cloud LLM requests, and retains 4-state CommandReceipt ledger locally!
        session.dispatchEventForTesting(.userTranscript("先停下", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stop")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertTrue(session.executionPermit.isRevoked)
        XCTAssertEqual(session.turnEpoch, epoch1 + 1)
        XCTAssertFalse(session.singleTrackPlan.isActive)
        XCTAssertEqual(session.singleTrackPlan.activeGoal, "")
        let cancelsAfterStop = await waitUntil { await transport.cancelResponseCount >= 1 }
        XCTAssertTrue(cancelsAfterStop)
        // Unwind in-flight `text hello` -> must still record cleanly into `retainedPostStopEffectLedger`!
        releaseGate.value?.resume()
        releaseGate.value = nil
        try await Task.sleep(nanoseconds: 40_000_000)

        let reqCountAfterStop = await transport.userTexts.count
        XCTAssertEqual(reqCountAfterStop, 1, ".stop must send ZERO cloud LLM requests")
        let retained: EffectLedger = try XCTUnwrap(session.retainedPostStopEffectLedger)
        XCTAssertTrue(retained.receipts.contains { $0.kind.contains("click") && $0.status == .succeeded && $0.postedEvents == 3 })
        XCTAssertTrue(retained.receipts.contains { $0.kind.contains("press enter") && $0.status == .skipped })
        XCTAssertTrue(retained.receipts.contains { $0.kind.contains("text") && $0.status == .succeeded && $0.deliveredUTF16Units == 5 })

        // Next `.run` lazily syncs the retained 4-state CommandReceipt ledger + honest continuation note to Terra!
        session.dispatchEventForTesting(.userTranscript("继续帮我整理一下", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_next_run")
        let req2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(req2)
        let rawLazySyncMsg = await transport.userTexts.last?.text
        let lazySyncMsg = try XCTUnwrap(rawLazySyncMsg)
        XCTAssertTrue(lazySyncMsg.contains("[EffectLedger]"), lazySyncMsg)
        XCTAssertTrue(lazySyncMsg.contains("click left -> succeeded (3 events)"), lazySyncMsg)
        XCTAssertTrue(lazySyncMsg.contains("press enter -> skipped"), lazySyncMsg)
        XCTAssertTrue(lazySyncMsg.contains("delivered 5 utf16 units"), lazySyncMsg)
        XCTAssertTrue(lazySyncMsg.contains(EffectLedger.continuationLedgerNote), lazySyncMsg)
        XCTAssertNil(session.retainedPostStopEffectLedger, "Retained ledger must be consumed once on next .run")

        // --- Part B: `.redirect` while running ---
        let epoch2 = session.turnEpoch
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext world\npress enter\n"))
        let parked2 = await waitUntil { releaseGate.value != nil }
        XCTAssertTrue(parked2)

        session.dispatchEventForTesting(.userTranscript("换成打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_redir")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.turnEpoch, epoch2 + 1, ".redirect must bump turnEpoch at 0ms")
        releaseGate.value?.resume()
        releaseGate.value = nil

        let req3 = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(req3, ".redirect must immediately dispatch new ActiveGoal + 4-state ledger")
        let rawRedirMsg2 = await transport.userTexts.last?.text
        let redirMsg = try XCTUnwrap(rawRedirMsg2)
        XCTAssertTrue(redirMsg.contains("换成打开备忘录"), redirMsg)
        XCTAssertTrue(redirMsg.contains("[EffectLedger]"), redirMsg)
        XCTAssertTrue(redirMsg.contains("click left -> succeeded (3 events)"), redirMsg)
        XCTAssertTrue(redirMsg.contains("press enter -> skipped"), redirMsg)
        XCTAssertTrue(redirMsg.contains(EffectLedger.continuationLedgerNote), redirMsg)
    }

    // MARK: - 5. In-Flight `.run` + Single-Flight `drain()` With Real postedEvents/deliveredUTF16Units & Lossless Partial Throw

    @MainActor
    func testInFlightRunKeepsSSEAliveAndDrainSendsCompleteActiveGoalAndRealFourStateCounts() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let router = ScriptedVoiceRouter { input in
            VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.96], latencyMs: 19.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Teams", bundleID: "com.microsoft.teams2", pid: 505) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        session.executeCommandOverrideForTesting = { (cmd: SkydiveAppEvent.Command) in
            if cmd.kind == .click {
                return DesktopInput.CompletedCommand(command: cmd, summary: "Clicked Teams", postedEvents: 2, deliveredUTF16Units: 0)
            }
            if cmd.kind == .text {
                return DesktopInput.CompletedCommand(command: cmd, summary: "Typed", postedEvents: 4, deliveredUTF16Units: 6)
            }
            return DesktopInput.CompletedCommand(command: cmd, summary: "ok", postedEvents: 1)
        }
        state.isVoiceActive = true
        state.phase = .listening

        // Partial `.run` starts opening Teams (`speechConfirmed == false`).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_inflight")
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_inflight")
        let req1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(req1)
        let epoch1 = session.turnEpoch
        XCTAssertFalse(session.singleTrackPlan.speechConfirmed)

        // While Round 1 SSE is actively streaming, authoritative Final extends the goal!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext hello!\n"))
        let fullGoal = "打开 Teams 给欣然发一条消息说到了"
        session.dispatchEventForTesting(.userTranscript(fullGoal, isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_inflight")
        await session.awaitVoiceRouterDrainForTesting()

        // Active SSE MUST stay alive (0 cancels, same epoch), while plan marks dirty with COMPLETE goal!
        let cancels = await transport.cancelResponseCount
        XCTAssertEqual(cancels, 0, "In-flight .run must NEVER cancel the active SSE stream")
        XCTAssertEqual(session.turnEpoch, epoch1)
        XCTAssertTrue(session.singleTrackPlan.isDirty)
        XCTAssertTrue(session.singleTrackPlan.speechConfirmed)
        XCTAssertEqual(session.singleTrackPlan.activeGoal, fullGoal)

        // Round 1 finishes with `stop\n` -> single-flight `drain()` automatically dispatches ONE continuation
        // carrying COMPLETE `ActiveGoal` (zero tail slicing!) + 4-state CommandLedger with exact counts + fresh screenshot!
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let req2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(req2, "Single-flight drain() must dispatch updated ActiveGoal after active round ends")
        let rawDrainMsg = await transport.userTexts.last?.text
        let drainMsg = try XCTUnwrap(rawDrainMsg)
        XCTAssertTrue(drainMsg.contains("User request:\n\(fullGoal)"), "drain() must send COMPLETE ActiveGoal without tail slicing:\n\(drainMsg)")
        XCTAssertTrue(drainMsg.contains("[EffectLedger]"), drainMsg)
        XCTAssertTrue(drainMsg.contains("click left -> succeeded (2 events)"), drainMsg)
        XCTAssertTrue(drainMsg.contains("text hello! -> succeeded (4 events, delivered 6 utf16 units)"), drainMsg)
        XCTAssertTrue(drainMsg.contains(EffectLedger.continuationLedgerNote), drainMsg)
        XCTAssertFalse(session.singleTrackPlan.isDirty)
    }

    @MainActor
    func testLosslessPartialDispatchProgressOnTypeTextFocusDriftThrow() async throws {
        // Verify CommandExecutor carries real deliveredUTF16Units across thrown focus-drift errors
        // (never losing partial UTF-16 progress to 0/0 or synthetic 1/0).
        let monitor = makeIsolatedPhysicalMonitor()
        var settings = DesktopInput.Settings()
        settings.postEvents = false
        let chunksPosted = SharedLockedBox<Int>(0)
        var delegates = CommandExecutor.Delegates()
        delegates.checkKeyboardInFlight = {
            // Allow first 2-unit chunk, then simulate focus drift before chunk 2!
            chunksPosted.value >= 1 ? .windowChanged : nil
        }
        delegates.onUnicodeChunkPosted = { _ in
            chunksPosted.mutate { $0 += 1 }
        }
        let executor = CommandExecutor(
            target: .localMac,
            settings: settings,
            physicalMonitor: monitor,
            delegates: delegates
        )

        let baseline = executor.captureDispatchProgressBaseline()
        let cmd = SkydiveAppEvent.Command(kind: .text, rawLine: "text abcdef", text: "abcdef")
        do {
            _ = try await executor.execute(cmd)
            XCTFail("Expected keyboardTargetBlocked(.partiallyDelivered) on mid-chunk focus drift")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(deliveryState, .partiallyDelivered)
            XCTAssertEqual(reason, .windowChanged)
        }
        let delta = executor.dispatchProgressDelta(since: baseline)
        XCTAssertEqual(delta.deliveredUTF16Units, 2, "CommandExecutor must preserve exact deliveredUTF16Units across throw")
    }

    // MARK: - 6. Confirm Gate Safety (Unconfirmed Partial NEVER Approves; Matching reviewID Approves; Mismatched Rejected)

    @MainActor
    func testConfirmGateSafetyPartialRunNeverApprovesAndReviewIDBindingEnforced() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let nowMono: TimeInterval = 3_000.0
        // Even an adversarial router returning `.run` on partial MUST NEVER approve Confirm Gate!
        let alwaysRunRouter = ScriptedVoiceRouter { _ in
            VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.99], latencyMs: 10.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 606) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: alwaysRunRouter
        )
        session.frontmostWindowIDProviderForTesting = { _ in 6060 }
        session.monotonicNowProvider = { nowMono }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Start Review #1
        let review1 = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 200, y: 200),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            actionSummary: "Send email",
            targetBundleID: "com.apple.finder",
            targetWindowID: 6060,
            nowMonotonic: nowMono
        )

        // 1) Unconfirmed partial `.run` MUST NEVER approve!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_part_conf")
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_part_conf")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review1.id as UUID?, "Unconfirmed partial .run must NEVER approve Confirm Gate")
        XCTAssertNil(session.appSession.latestReviewOutcome)

        // 2) Stale/mismatched reviewID (speech started during review1, then review2 replaced review1 before Final) MUST NOT approve review2!
        _ = session.appSession.cancelPendingReview(expectedReviewID: review1.id, source: "test_replace", nowMonotonic: nowMono)
        let review2 = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 250, y: 250),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            actionSummary: "Delete file",
            targetBundleID: "com.apple.finder",
            targetWindowID: 6060,
            nowMonotonic: nowMono
        )
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_part_conf")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, review2.id as UUID?, "Mismatched onset reviewID must NEVER approve review2")

        // 3) Final `.run` whose speech started DURING review2 (matching reviewID) approves cleanly!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_match_rev2")
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_match_rev2")
        let approved = await waitUntil { session.appSession.latestReviewOutcome?.reviewID == review2.id }
        XCTAssertTrue(approved, "Final .run with matching reviewID must approve Confirm Gate")
        if case .approved(let src) = session.appSession.latestReviewOutcome?.resolution {
            XCTAssertEqual(src, "final_voice")
        } else {
            XCTFail("Expected .approved(final_voice)")
        }
    }

    // MARK: - 7. Sliding-Window CAM++ in VoiceSpeakerAudioTap & .other Short-Circuit vs Pure Brake

    @MainActor
    func testSlidingWindowCAMPlusPlusLiveRefreshAndOtherShortCircuitExceptEmergencyBrake() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let ownerVec = makeUnitEmbedding(axis: 0)
        let otherVec = makeUnitEmbedding(axis: 1)
        let currentSpeakerVec = SharedLockedBox<[Float]>(otherVec)
        let backend = ClosureSpeakerEmbeddingBackend { _ in currentSpeakerVec.value }
        let engine = SpeakerEmbeddingEngine(backend: backend)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-campp-live-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let store = SpeakerProfileStore(storageURL: tmpURL, loadFromDisk: false)
        XCTAssertTrue(store.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))

        let clock = OSAllocatedUnfairLock(initialState: TimeInterval(500.0))
        let tap = VoiceSpeakerAudioTap(
            engine: engine,
            profileStore: store,
            nowProvider: { clock.withLock { $0 } },
            deviceBucketProvider: { .builtInMic }
        )

        // Feed >= 1000ms of non-owner voiced PCM -> live sliding-window CAM++ classifies `.other` asynchronously!
        tap.markSpeechStarted(utteranceID: "u_bystander")
        tap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 400))
        await tap.awaitLiveWindowEvaluationForTesting()
        XCTAssertEqual(tap.liveSpeakerHint(forUtteranceID: "u_bystander"), .unknown, "< 600ms must stay .unknown")

        clock.withLock { $0 += 0.6 }
        tap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 700)) // total 1100ms >= 1000ms
        await tap.awaitLiveWindowEvaluationForTesting()
        XCTAssertEqual(tap.liveSpeakerHint(forUtteranceID: "u_bystander"), .other, "High-confidence non-owner >=1000ms must classify .other")

        // Switch to owner voice on a new utterance -> >=600ms refreshes to `.owner`!
        currentSpeakerVec.value = ownerVec
        tap.markSpeechStarted(utteranceID: "u_owner_live")
        clock.withLock { $0 += 0.6 }
        tap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 700))
        await tap.awaitLiveWindowEvaluationForTesting()
        XCTAssertEqual(tap.liveSpeakerHint(forUtteranceID: "u_owner_live"), .owner)

        // Now verify DesktopSession integration:
        // - `.other` short-circuits to `.ambient` at 0ms (0 router RPCs, never disturbs running turn!)
        // - pure emergency brake (`"停"`) STILL stops at 0ms even when `liveSpeaker == .other`!
        // - `.unknown` still routes through Gemma semantically!
        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let router = ScriptedVoiceRouter { input in
            VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 15.0)
        }
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame }, postActionSleep: { _ in }),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // 1) `.unknown` routes through Gemma semantically -> `.run`.
        session.liveSpeakerHintOverrideForTesting = { (_: String?, _: String) -> LiveSpeakerHint in .unknown }
        session.dispatchEventForTesting(.userTranscript("打开音乐", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_unk")
        let sent1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(sent1)
        XCTAssertEqual(router.recordedInputs.count, 1)
        XCTAssertEqual(router.recordedInputs[0].liveSpeaker, .unknown)
        let activeEpoch = session.turnEpoch

        // 2) `.other` non-brake mid-turn -> 0ms short-circuit `.ambient` (0 router RPCs, epoch unchanged!).
        session.liveSpeakerHintOverrideForTesting = { (_: String?, _: String) -> LiveSpeakerHint in .other }
        session.dispatchEventForTesting(.userTranscript("你晚上吃啥", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_other_chat")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(router.recordedInputs.count, 1, ".other must short-circuit before calling Gemma router")
        XCTAssertEqual(session.turnEpoch, activeEpoch, ".other short-circuit .ambient must never disturb running turn")
        XCTAssertEqual(session.routerRecentAmbientBuffer.snapshot().last?.speaker, LiveSpeakerHint.other as LiveSpeakerHint?)

        // 3) Pure emergency brake `"停"` STILL overrides `.other` at 0ms!
        session.dispatchEventForTesting(.userTranscript("停", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_other_brake")
        XCTAssertEqual(session.turnEpoch, activeEpoch + 1, "Pure emergency brake must override .other at 0ms")
        XCTAssertTrue(session.executionPermit.isRevoked)
        let finalReqCount = await transport.userTexts.count
        XCTAssertEqual(finalReqCount, 1, "Emergency .stop must send 0 cloud LLM requests")
    }

    // MARK: - 8. Cloud & Fallback 5-Class Router Contract (`CloudDecisionSidecarClient.route`)

    func testCloudAndFallbackRouterSupportsFiveClassContract() async {
        // Fallback when router is disabled (`mode == .off`)
        let disabledClient = CloudDecisionSidecarClient(
            config: EnvConfig(values: ["SKYDIVE_CLOUD_DECISION_MODE": "off"])
        )

        let brakeVerdict = await disabledClient.route(VoiceRouterInput(state: .running, activeGoal: "open", speechConfirmed: false, text: "停", liveSpeaker: .other))
        XCTAssertEqual(brakeVerdict.decision, .stop)
        XCTAssertEqual(brakeVerdict.shortCircuitedReason, "brake_only")

        let otherVerdict = await disabledClient.route(VoiceRouterInput(state: .running, activeGoal: "open", speechConfirmed: true, text: "帮我关掉", liveSpeaker: .other))
        XCTAssertEqual(otherVerdict.decision, .ambient)
        XCTAssertEqual(otherVerdict.shortCircuitedReason, "speaker_other")

        let idlePartial = await disabledClient.route(VoiceRouterInput(state: .idle, speechConfirmed: false, text: "打开", liveSpeaker: .unknown))
        XCTAssertEqual(idlePartial.decision, .wait)

        let idleFinal = await disabledClient.route(VoiceRouterInput(state: .idle, speechConfirmed: true, text: "打开计算器", liveSpeaker: .unknown))
        XCTAssertEqual(idleFinal.decision, .run)

        let confirmPartial = await disabledClient.route(VoiceRouterInput(state: .confirmPending, speechConfirmed: false, text: "确认", liveSpeaker: .owner))
        XCTAssertEqual(confirmPartial.decision, .wait, "Unconfirmed partial must NEVER approve confirm_pending in fallback mode")

        let confirmFinalCancel = await disabledClient.route(VoiceRouterInput(state: .confirmPending, speechConfirmed: true, text: "取消", liveSpeaker: .owner))
        XCTAssertEqual(confirmFinalCancel.decision, .stop)

        let confirmFinalApprove = await disabledClient.route(VoiceRouterInput(state: .confirmPending, speechConfirmed: true, text: "确认发送", liveSpeaker: .owner))
        XCTAssertEqual(confirmFinalApprove.decision, .run)
    }
}
