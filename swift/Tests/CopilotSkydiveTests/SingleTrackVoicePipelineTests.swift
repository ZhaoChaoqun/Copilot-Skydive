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
            "SKYDIVE_SPEAKER_ADMISSION_MODE": "active",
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
                "SKYDIVE_SPEAKER_ADMISSION_MODE": "active",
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
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_KV_WARMUP": "0",
                "SKYDIVE_SPEAKER_ADMISSION_MODE": "active",
            ]),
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

        // P1 #6 / Round-2 #4: Disabled/offline fallback in `.running` MUST NOT default ordinary
        // non-brake Final to `.redirect` (never preempts/aborts in-flight SSE like #183), and returns
        // `.run` so real follow-up additions (e.g. "再打开 Safari") drain cleanly once the round ends.
        let runningFollowUp = await disabledClient.route(
            VoiceRouterInput(state: .running, activeGoal: "打开备忘录", speechConfirmed: true, text: "再打开 Safari", liveSpeaker: .unknown)
        )
        XCTAssertEqual(runningFollowUp.decision, .run, "Disabled/offline fallback while running must route non-brake Final as non-preemptive .run (never .redirect)")

        // Compound `.brakeAndSteer` still redirects at 0ms under offline fallback.
        let runningCompoundRedirect = await disabledClient.route(
            VoiceRouterInput(state: .running, activeGoal: "给欣然发消息", speechConfirmed: true, text: "别发，改成明天下午再发", liveSpeaker: .unknown)
        )
        XCTAssertEqual(runningCompoundRedirect.decision, .redirect)
    }

    // MARK: - 9. P0 #1: Compound .brakeAndSteer Sync Permit Revoke & Partial .redirect Hygiene

    @MainActor
    func testCompoundBrakeAndSteerRevokesPermitSynchronouslyBeforeAsyncRouterAndPartialRedirectDoesNotDispatchFragment() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let executedActions = SharedLockedBox<[String]>([])
        let routerGate = SharedLockedBox<CheckedContinuation<VoiceRouterVerdict, Never>?>(nil)

        let router = ScriptedVoiceRouter { input in
            if input.state == .idle && input.speechConfirmed {
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.98], latencyMs: 5.0)
            }
            if input.text.contains("别发，改成") || input.text.contains("不对，开") {
                return await withCheckedContinuation { cont in
                    routerGate.value = cont
                }
            }
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 5.0)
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
                frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 810) },
                textAction: { text in executedActions.mutate { $0.append("text:\(text)") }; return (true, nil) },
                pressKeysAction: { key, _ in executedActions.mutate { $0.append("press:\(key)") }; return true },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 8101 }
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Turn 1 starts, types draft, and parks `press enter` behind an active voice hold.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_t1")
        session.dispatchEventForTesting(.userTranscript("给张三发消息", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_t1")
        let t1Sent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(t1Sent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_corr")
        session.dispatchEventForTesting(.assistantTextDelta("text hello\npress enter\n"))
        let parked = await waitUntil {
            executedActions.value == ["text:hello"] && session.replyState.executingCommandKind == .press
        }
        XCTAssertTrue(parked)
        let permit = session.executionPermit
        XCTAssertTrue(permit.isHeld)

        // Part A: Compound `.brakeAndSteer` partial arrives while async router is suspended ->
        // ExecutionPermit MUST be revoked SYNCHRONOUSLY before awaiting Gemma/Cloud router!
        session.dispatchEventForTesting(
            .userTranscript("别发，改成明天", isFinal: false, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_corr"
        )
        XCTAssertTrue(permit.isRevoked, "Compound .brakeAndSteer MUST revoke ExecutionPermit synchronously before async router returns")
        let runnerDone = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(runnerDone)
        XCTAssertEqual(executedActions.value, ["text:hello"], "Queued Enter must NEVER fire during async router wait")

        // Part B: Async router returns `.redirect` on unconfirmed partial (`speechConfirmed == false`) ->
        // MUST NOT waste a cloud LLM round dispatching half-spoken fragment; cancels wrong execution
        // locally (0 extra cloud calls) and waits for confirmed Final!
        let gateArmed = await waitUntil { routerGate.value != nil }
        XCTAssertTrue(gateArmed)
        routerGate.value?.resume(returning: VoiceRouterVerdict(decision: .redirect, probabilities: [.redirect: 0.94], latencyMs: 12.0))
        routerGate.value = nil
        await session.awaitVoiceRouterDrainForTesting()
        try? await Task.sleep(nanoseconds: 40_000_000)

        let reqCountAfterPartialRedirect = await transport.userTexts.count
        XCTAssertEqual(reqCountAfterPartialRedirect, 1, "Unconfirmed partial .redirect must send ZERO cloud LLM requests")
        XCTAssertFalse(session.singleTrackPlan.isActive, "Wrong in-flight turn must be locally cancelled while waiting for confirmed Final")
        XCTAssertNotNil(session.retainedPostStopEffectLedger, "4-state CommandReceipt ledger must be retained for confirmed replacement Final")

        // Confirmed Final arrives -> dispatches ONE clean turn with complete replacement goal + 4-state ledger!
        session.dispatchEventForTesting(
            .userTranscript("别发，改成明天下午再发", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_corr"
        )
        let finalDispatched = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(finalDispatched)
        let rawMsg2 = await transport.userTexts.last?.text
        let msg2 = try XCTUnwrap(rawMsg2)
        XCTAssertTrue(msg2.contains("别发，改成明天下午再发"), msg2)
        XCTAssertTrue(msg2.contains("[EffectLedger]"), msg2)
        XCTAssertTrue(msg2.contains("text hello -> succeeded"), msg2)
        XCTAssertTrue(msg2.contains("press enter -> skipped"), msg2)
    }

    // MARK: - 10. P0 #2: Confirm Gate Anti-Stitching & Zero Cross-Utterance onsetReviewID Borrowing

    @MainActor
    func testConfirmGateNeverStitchesMultiUIDOrBorrowsCrossUtteranceOnsetReviewID() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let nowMono: TimeInterval = 4_000.0
        let router = ScriptedVoiceRouter { input in
            if input.state == .confirmPending {
                return VoiceRouterVerdict(
                    decision: input.speechConfirmed ? .run : .wait,
                    probabilities: [.run: 0.96],
                    latencyMs: 5.0
                )
            }
            return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.9], latencyMs: 5.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 820) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 8201 }
        session.monotonicNowProvider = { nowMono }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Utterance B starts BEFORE Review R exists (`onsetReviewID == nil`).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_pre_review")

        // Review R arms for Mail Send (`mail_send_hotkey`).
        let reviewR = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 200, y: 200),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            ruleID: "mail_send_hotkey",
            actionSummary: "Send Mail",
            targetBundleID: "com.apple.mail",
            targetWindowID: 8201,
            nowMonotonic: nowMono
        )

        // Part A (Anti-stitching): UID A says partial "确认" (held as .wait), then UID B says Final "发送" ->
        // TranscriptFeed MUST isolate single UID so "确认" + "发送" NEVER stitch into "确认发送"!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stitch_a")
        session.dispatchEventForTesting(.userTranscript("确认", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stitch_a")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, reviewR.id as UUID?)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stitch_b")
        session.dispatchEventForTesting(.userTranscript("发送", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stitch_b")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertNil(
            session.appSession.latestReviewOutcome.flatMap { outcome -> String? in
                if case .approved(let s) = outcome.resolution { return s }
                return nil
            },
            "Multi-UID fragments ('确认' + '发送') must NEVER stitch to approve Confirm Gate"
        )

        // Part B (Zero cross-utterance onsetReviewID borrowing):
        // Re-arm Review R2. UID A starts DURING R2 (`onsetReviewID = R2`) and parks in `.wait`.
        // Then pre-review UID `u_pre_review` (which has `onsetReviewID = nil`) delivers Final `"确认发送"`.
        // `scheduleRouteAndDrain` MUST NOT borrow UID A's `R2` onto `u_pre_review`!
        let reviewR2 = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 220, y: 220),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            ruleID: "mail_send_hotkey",
            actionSummary: "Send Mail 2",
            targetBundleID: "com.apple.mail",
            targetWindowID: 8201,
            nowMonotonic: nowMono + 1.0
        )
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_during_r2")
        session.dispatchEventForTesting(.userTranscript("等下", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_during_r2")
        await session.awaitVoiceRouterDrainForTesting()

        session.dispatchEventForTesting(.userTranscript("确认发送", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_pre_review")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(
            session.appSession.currentPendingReview?.id,
            reviewR2.id as UUID?,
            "Pre-review utterance with nil onsetReviewID must NEVER borrow another UID's onsetReviewID to approve R2"
        )
    }

    // MARK: - 11. P1 #3: Segmented ActiveGoal by UID + Lossless Literal Revision (ABC->abc, 1.5->1,5) + Executed vs Zero-Action Boundary

    func testSegmentedActiveGoalPreservesPriorUIDsAndLosslessLiteralComparison() {
        var plan = SingleTrackPlan()

        // 1) Utterance A ("打开 Teams", confirmed) starts turn.
        plan.begin(goal: "打开 Teams", turnEpoch: 1, speechConfirmed: true, utteranceIDs: ["uA"])
        XCTAssertEqual(plan.activeGoal, "打开 Teams")
        XCTAssertTrue(plan.speechConfirmed)
        XCTAssertFalse(plan.isDirty)

        // 2) Utterance B partial ("给欣然", unconfirmed) appends segment B without overwriting A,
        //    and flips `speechConfirmed == false` (B NEVER inherits A's commit eligibility!).
        XCTAssertTrue(plan.applyInFlightRun(text: "给欣然", speechConfirmed: false, utteranceIDs: ["uB"]))
        XCTAssertEqual(plan.activeGoal, "打开 Teams给欣然")
        XCTAssertFalse(plan.speechConfirmed, "Unconfirmed follow-up segment B must flip plan.speechConfirmed to false")
        XCTAssertTrue(plan.isDirty)

        // 3) Utterance B Final ("给欣然发消息", confirmed) updates ONLY segment B and preserves A verbatim!
        XCTAssertTrue(plan.applyInFlightRun(text: "给欣然发消息", speechConfirmed: true, utteranceIDs: ["uB"]))
        XCTAssertEqual(plan.activeGoal, "打开 Teams给欣然发消息")
        XCTAssertTrue(plan.speechConfirmed, "Once both A and B are confirmed, plan.speechConfirmed becomes true")
        XCTAssertTrue(plan.isDirty)

        // 4) Lossless literal comparison: case (`ABC -> abc`) and punctuation (`1.5 -> 1,5`) are NEVER swallowed;
        //    reverting `A -> B -> A` cleanly resets `isDirty = false`!
        var casePlan = SingleTrackPlan()
        casePlan.begin(goal: "Type ABC", turnEpoch: 2, speechConfirmed: false, utteranceIDs: ["uCase"])
        XCTAssertTrue(casePlan.applyInFlightRun(text: "Type abc", speechConfirmed: true, utteranceIDs: ["uCase"]))
        XCTAssertTrue(casePlan.isDirty, "Case revision 'Type ABC' -> 'Type abc' must mark plan dirty")
        XCTAssertFalse(casePlan.applyInFlightRun(text: "Type ABC", speechConfirmed: true, utteranceIDs: ["uCase"]))
        XCTAssertFalse(casePlan.isDirty, "Reverting A -> B -> A must cleanly reset isDirty = false")

        var punctPlan = SingleTrackPlan()
        punctPlan.begin(goal: "Send 1.5", turnEpoch: 3, speechConfirmed: false, utteranceIDs: ["uPunct"])
        XCTAssertTrue(punctPlan.applyInFlightRun(text: "Send 1,5", speechConfirmed: true, utteranceIDs: ["uPunct"]))
        XCTAssertTrue(punctPlan.isDirty, "Internal punctuation revision 'Send 1.5' -> 'Send 1,5' must mark plan dirty")

        // 5) Completed-turn anchor:
        //    - Executed turn (`executedExternalOrVisual == true`): identical literal Final suppressed,
        //      but case/punctuation revisions (`Type abc`, `Send 1,5`) NEVER suppressed!
        //    - Zero-action turn (`executedExternalOrVisual == false`): even identical literal Final NEVER suppressed!
        var executedPlan = SingleTrackPlan()
        executedPlan.begin(goal: "Type ABC", turnEpoch: 4, speechConfirmed: false, utteranceIDs: ["uExec"])
        executedPlan.complete(executedExternalOrVisual: true, hadHardRefusal: false, at: 100.0)
        XCTAssertTrue(executedPlan.shouldSuppressCompletedFinal(text: "  Type ABC  ", utteranceIDs: ["uExec"], at: 101.0))
        XCTAssertFalse(executedPlan.shouldSuppressCompletedFinal(text: "Type abc", utteranceIDs: ["uExec"], at: 101.0))

        var zeroActionPlan = SingleTrackPlan()
        zeroActionPlan.begin(goal: "Type ABC", turnEpoch: 5, speechConfirmed: false, utteranceIDs: ["uZero"])
        zeroActionPlan.complete(executedExternalOrVisual: false, hadHardRefusal: false, at: 100.0)
        XCTAssertFalse(
            zeroActionPlan.shouldSuppressCompletedFinal(text: "Type ABC", utteranceIDs: ["uZero"], at: 101.0),
            "Zero-action misfire turn must NEVER suppress identical authoritative Final"
        )
    }

    // MARK: - 12. P1 #4: Bounded Async .stop, Empty Final Cancel, Double-Escape Initial UID, Idle Re-Drain & Dirty-Goal Capture Guard

    @MainActor
    func testBoundedAsyncStopEmptyFinalDoubleEscapeIdleRedrainAndDirtyGoalCaptureGuard() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let allowCapture = SharedLockedBox(true)
        let stopGate = SharedLockedBox<CheckedContinuation<VoiceRouterVerdict, Never>?>(nil)

        let router = ScriptedVoiceRouter { input in
            if input.text == "停旧审阅" {
                return await withCheckedContinuation { cont in stopGate.value = cont }
            }
            if input.state == .running && input.text == "尾声待定" {
                return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.9], latencyMs: 5.0)
            }
            if input.state == .idle && input.text == "尾声待定" {
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.96], latencyMs: 5.0)
            }
            if input.text == "继续追加" {
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 5.0)
            }
            if input.text == "幻觉草稿" || input.text == "双击中断初始" {
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.97], latencyMs: 5.0)
            }
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 5.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in allowCapture.value ? frame : nil },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 830) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 8301 }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // --- A. Bounded async `.stop` from replaced Review A MUST NOT cancel newly created Review B
        //        and MUST NOT consume younger UID from TranscriptFeed! ---
        let reviewA = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 100, y: 100),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            actionSummary: "Review A",
            targetBundleID: "com.apple.Notes",
            targetWindowID: 8301,
            nowMonotonic: 100.0
        )
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stale_stop")
        session.dispatchEventForTesting(.userTranscript("停旧审阅", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stale_stop")
        let gateWaiting = await waitUntil { stopGate.value != nil }
        XCTAssertTrue(gateWaiting)

        // Replace Review A with Review B while async `.stop` for Review A is still awaiting!
        _ = session.appSession.cancelPendingReview(expectedReviewID: reviewA.id, source: "test_replace", nowMonotonic: 101.0)
        let reviewB = try session.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 120, y: 120),
            mode: .hardApproval,
            turnEpoch: session.turnEpoch,
            actionSummary: "Review B",
            targetBundleID: "com.apple.Notes",
            targetWindowID: 8301,
            nowMonotonic: 102.0
        )
        // Release stale async `.stop` from Review A -> Review B MUST survive untouched!
        stopGate.value?.resume(returning: VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 0.99], latencyMs: 10.0))
        stopGate.value = nil
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.appSession.currentPendingReview?.id, reviewB.id as UUID?, "Stale async .stop from replaced Review A must NEVER cancel Review B")
        _ = session.appSession.cancelPendingReview(expectedReviewID: reviewB.id, source: "cleanup", nowMonotonic: 103.0)

        // --- B. Empty Final cancels unconfirmed in-flight partial turn cleanly ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_empty_cancel")
        session.dispatchEventForTesting(.userTranscript("幻觉草稿", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_empty_cancel")
        let hallucinationStarted = await waitUntil { await transport.userTexts.count == 1 && session.singleTrackPlan.isActive }
        XCTAssertTrue(hallucinationStarted)
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_empty_cancel")
        XCTAssertFalse(session.singleTrackPlan.isActive, "Empty Final for unconfirmed partial turn must cancel in-flight work")
        XCTAssertTrue(session.transcriptFeed.isEmpty)

        // --- C. Double-Escape on initial partial-dispatched UID BEFORE first `speechStopped` cannot resurrect ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_init_esc")
        session.dispatchEventForTesting(.userTranscript("双击中断初始", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_init_esc")
        let initStarted = await waitUntil { await transport.userTexts.count == 2 && session.singleTrackPlan.isActive }
        XCTAssertTrue(initStarted)
        XCTAssertEqual(session.handleDoubleEscape(), .interruptedActiveTurn)
        XCTAssertFalse(session.singleTrackPlan.isActive)
        // Delayed Final for `u_init_esc` arrives AFTER Double-Escape -> MUST NOT resubmit!
        session.dispatchEventForTesting(.userTranscript("双击中断初始", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_init_esc")
        await session.awaitVoiceRouterDrainForTesting()
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countAfterEscFinal = await transport.userTexts.count
        XCTAssertEqual(countAfterEscFinal, 2, "Initial UID interrupted by Double-Escape before speechStopped must NEVER resurrect")

        // --- D. `completeActiveTurn` -> `.idle` re-drain for `.wait` text from final 200ms of T1 ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_t1_end")
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_t1_end")
        let t1EndSent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(t1EndSent)
        session.dispatchEventForTesting(.responseCreated)
        // In final 200ms of T1, new utterance routes `.wait` while `running`.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_tail_wait")
        session.dispatchEventForTesting(.userTranscript("尾声待定", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_tail_wait")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertEqual(session.transcriptFeed.text, "尾声待定")
        // T1 finishes -> `completeActiveTurn` MUST immediately re-drain "尾声待定" in `.idle`!
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let redrained = await waitUntil { await transport.userTexts.count == 4 }
        XCTAssertTrue(redrained, "completeActiveTurn must re-drain .wait text from T1's final 200ms in .idle")
        let rawRedrain = await transport.userTexts.last?.text
        XCTAssertTrue(rawRedrain?.contains("尾声待定") == true)

        // --- E. Dirty-goal capture-failure guard: NEVER dispatch pictureless continuation when capture returns nil ---
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_dirty_cap")
        session.dispatchEventForTesting(.userTranscript("继续追加", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_dirty_cap")
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertTrue(session.singleTrackPlan.isDirty)
        allowCapture.value = false
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let failedCleanly = await waitUntil { !session.singleTrackPlan.isActive && session.state.lastError != nil }
        XCTAssertTrue(failedCleanly, "Dirty-goal continuation must fail cleanly when screenshot capture returns nil")
        let countAfterCaptureFail = await transport.userTexts.count
        XCTAssertEqual(countAfterCaptureFail, 4, "Dirty-goal continuation must NEVER run pictureless")
    }

    // MARK: - 13. P1 #5: Interrupted-Epoch Retention (redirect->stop & stop->run), Spotlight Hot-Reuse 4 Events & Multi-Step Move Yield

    @MainActor
    func testInterruptedEpochRetentionSpotlightHotReuseEventsAndMultiStepMoveYield() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let gateE = SharedLockedBox<CheckedContinuation<DesktopInput.CompletedCommand, Error>?>(nil)
        let enteredE = SharedLockedBox(false)

        let router = ScriptedVoiceRouter { input in
            if input.state == .running && input.text == "改方向" {
                return VoiceRouterVerdict(decision: .redirect, probabilities: [.redirect: 0.98], latencyMs: 5.0)
            }
            return CloudDecisionSidecarClient.deterministicFallbackRoute(input, reason: "test")
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 840) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 8401 }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // --- A. `redirect (E -> E+1) -> stop (E+1 -> E+2)`: late receipt from E merges into retainedPostStopEffectLedger! ---
        session.executeCommandOverrideForTesting = { cmd in
            if cmd.kind == .click {
                enteredE.value = true
                return try await withCheckedThrowingContinuation { cont in
                    gateE.value = cont
                }
            }
            return DesktopInput.CompletedCommand(command: cmd, summary: "ok", postedEvents: 2)
        }
        session.dispatchEventForTesting(.userTranscript("打开按钮", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_e1")
        let s1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(s1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\n"))
        let hitE = await waitUntil { enteredE.value && gateE.value != nil }
        XCTAssertTrue(hitE)

        // Redirect (E -> E+1), then immediately `.stop` (E+1 -> E+2) BEFORE command from E finishes!
        session.dispatchEventForTesting(.userTranscript("改方向", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_redir1")
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.userTranscript("停", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stop1")
        XCTAssertFalse(session.singleTrackPlan.isActive)

        // Now late command from original epoch E completes -> MUST merge into `retainedPostStopEffectLedger`!
        gateE.value?.resume(returning: DesktopInput.CompletedCommand(
            command: SkydiveAppEvent.Command(kind: .click),
            summary: "Late click E",
            postedEvents: 3
        ))
        gateE.value = nil
        let mergedPostStop = await waitUntil {
            session.retainedPostStopEffectLedger?.receipts.contains { $0.kind.contains("click") && $0.postedEvents == 3 } == true
        }
        XCTAssertTrue(mergedPostStop, "Late receipt from epoch E after redirect->stop must merge into retainedPostStopEffectLedger")

        // --- B. `stop (E2 -> E2+1) -> immediate run (E2+2)`: late receipt from E2 merges into active `effectLedger`! ---
        enteredE.value = false
        session.dispatchEventForTesting(.userTranscript("再次点击", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_e2")
        let s2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(s2)
        // Verify turn 2 also lazily received the retained receipt from Part A!
        let rawMsgA = await transport.userTexts.last?.text
        XCTAssertTrue(rawMsgA?.contains("click") == true && rawMsgA?.contains("3 events") == true)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\n"))
        let hitE2 = await waitUntil { enteredE.value && gateE.value != nil }
        XCTAssertTrue(hitE2)

        // `.stop`, then IMMEDIATELY `.run` BEFORE E2's command returns!
        session.dispatchEventForTesting(.userTranscript("停", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_stop2")
        session.dispatchEventForTesting(.userTranscript("立刻执行新目标", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_run_imm")
        let s3 = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(s3)

        // Now E2 finishes late -> MUST merge directly into active Turn 3's `effectLedger`!
        gateE.value?.resume(returning: DesktopInput.CompletedCommand(
            command: SkydiveAppEvent.Command(kind: .click),
            summary: "Late click E2",
            postedEvents: 4
        ))
        gateE.value = nil
        let mergedIntoActive = await waitUntil {
            session.effectLedger.receipts.contains { $0.kind.contains("click") && $0.postedEvents == 4 }
        }
        XCTAssertTrue(mergedIntoActive, "Late receipt from epoch E2 after stop->immediate run must merge into active effectLedger")
        session.interrupt(playCue: false)

        // --- C. Spotlight hot-reuse (`Cmd+A`, `Backspace`) records real 4 posted events (NOT 0!) ---
        let hotTransport = SharedMockRealtimeTransport()
        let hotSession = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: hotTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Spotlight", bundleID: "com.apple.Spotlight", pid: 841) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor()
        )
        defer { hotSession.interrupt(playCue: false) }
        hotSession.spotlightWindowSnapshotProvider = {
            DesktopSession.SpotlightWindowSnapshot(
                campoOverlayWindowIDs: [901],
                queryFocus: .window(901),
                queryText: "old query"
            )
        }
        hotSession.executeCommandOverrideForTesting = { cmd in
            // Each press (`cmd+a`, `backspace`) posts 2 real events (keyDown + keyUp) -> 4 total!
            DesktopInput.CompletedCommand(command: cmd, summary: "Pressed \(cmd.keyToken ?? "")", postedEvents: 2)
        }
        hotSession.submitTextPrompt("Open Spotlight")
        let hotSent = await waitUntil { await hotTransport.userTexts.count == 1 }
        XCTAssertTrue(hotSent)
        hotSession.dispatchEventForTesting(.responseCreated)
        hotSession.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\n"))
        let hotDone = await waitUntil {
            hotSession.effectLedger.receipts.contains { $0.kind.contains("hotkey spotlight") }
        }
        XCTAssertTrue(hotDone)
        let hotReceipt = try XCTUnwrap(hotSession.effectLedger.receipts.first { $0.kind.contains("hotkey spotlight") })
        XCTAssertEqual(hotReceipt.status, .succeeded)
        XCTAssertEqual(hotReceipt.postedEvents, 4, "Spotlight hot-reuse (Cmd+A + Backspace) must record real 4 posted events, not 0")

        // --- D. Multi-step `move` physical yield records `.interrupted` with measured progress (NOT `.skipped`) ---
        let moveMonitor = PhysicalInputMonitor(
            quietPeriods: .zero,
            hardwareHoldProbe: PhysicalInputMonitor.HardwareHoldProbe(
                isMouseButtonDown: { _ in false },
                isKeyDown: { _ in false },
                modifierFlags: { [] }
            )
        )
        let moveTransport = SharedMockRealtimeTransport()
        let moveSession = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: moveTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 842) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: moveMonitor
        )
        defer { moveSession.interrupt(playCue: false) }
        moveSession.commandExecutor.settings.postEvents = false
        let stepsDispatched = OSAllocatedUnfairLock(initialState: 0)
        moveSession.commandExecutor.delegates.postPointerStepOverride = { _, _, _, _ in
            let next = stepsDispatched.withLock { val -> Int in
                val += 1
                return val
            }
            if next == 3 {
                // Inject physical mouse conflict mid-move after 2 waypoints already posted!
                _ = moveMonitor.recordObservedMouseEvent(
                    at: CGPoint(x: 500, y: 500),
                    isScroll: false,
                    timestamp: ProcessInfo.processInfo.systemUptime + 10.0,
                    deltaX: 30.0,
                    deltaY: 0.0
                )
                throw DesktopControlError.userInputConflict("User moved mouse mid-trajectory")
            }
            return 1
        }
        moveSession.submitTextPrompt("Move mouse smoothly")
        let moveSent = await waitUntil { await moveTransport.userTexts.count == 1 }
        XCTAssertTrue(moveSent)
        moveSession.dispatchEventForTesting(.responseCreated)
        moveSession.dispatchEventForTesting(.assistantTextDelta("move 900,600 200\nclick\n"))
        let interruptedRecorded = await waitUntil {
            moveSession.effectLedger.receipts.contains { $0.kind.contains("move") && $0.status == .interrupted }
        }
        XCTAssertTrue(interruptedRecorded, "Multi-step move interrupted by physical yield must record .interrupted (NOT .skipped)")
        let moveReceipt = try XCTUnwrap(moveSession.effectLedger.receipts.first { $0.kind.contains("move") })
        XCTAssertEqual(moveReceipt.status, .interrupted)
        XCTAssertEqual(moveReceipt.postedEvents, 2, "Must record exact 2 measured posted events before mid-move conflict")
        XCTAssertFalse(moveSession.effectLedger.cancelledDescriptions.contains { $0.contains("move") })
        XCTAssertTrue(moveSession.effectLedger.cancelledDescriptions.contains { $0.contains("click") })
    }

    // MARK: - 14. P1 #6: Cloud SystemOne Single-Flight, Cadence Throttle & Idle-Only final_anti_drop_convergence

    func testCloudSystemOneRouterSingleFlightCadenceThrottleAndIdleOnlyAntiDrop() async {
        let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_000.0))
        let cfg = EnvConfig(values: [
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_BACKEND": "cloud",
            "SKYDIVE_DECISION_ENDPOINT": "https://unit-test.services.ai.azure.com",
            "SKYDIVE_DECISION_API_KEY": "test-key",
            "SKYDIVE_DECISION_CADENCE_MS": "400",
            "SKYDIVE_DECISION_TIMEOUT_MS": "2000",
        ])

        SingleTrackCloudRouterHTTPProtocol.reset { _ in
            // Low pStart (0.12 < threshold), low pCancel (0.02) in canonical Microsoft SystemOne schema.
            .json(
                statusCode: 200,
                body: #"{"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.12},"is_cancel_or_correction":{"type":"noul","noul":0.02}},"usage":{"input_tokens":120,"output_tokens":2}}"#
            )
        }
        let client = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [SingleTrackCloudRouterHTTPProtocol.self],
            monotonicNowProvider: { clock.withLock { $0 } }
        )

        // 1) Low-start non-cancel Final when `.idle` -> `final_anti_drop_convergence` -> `.run`!
        let idleLowStart = await client.route(
            VoiceRouterInput(state: .idle, speechConfirmed: true, text: "帮我看一下", liveSpeaker: .unknown)
        )
        XCTAssertEqual(idleLowStart.decision, .run)
        XCTAssertEqual(idleLowStart.shortCircuitedReason, "final_anti_drop_convergence")
        XCTAssertEqual(SingleTrackCloudRouterHTTPProtocol.requestCount, 1)

        // 2) Low-start non-cancel Final when `.running` -> NEVER `.run`! Stays `.ambient`!
        clock.withLock { $0 += 1.0 }
        let runningLowStart = await client.route(
            VoiceRouterInput(state: .running, activeGoal: "发消息", speechConfirmed: true, text: "他也不是很稳定啊", liveSpeaker: .unknown)
        )
        XCTAssertEqual(runningLowStart.decision, .ambient, "final_anti_drop_convergence must be restricted strictly to .idle")
        XCTAssertEqual(SingleTrackCloudRouterHTTPProtocol.requestCount, 2)

        // 3) Rapid non-final partial within `cadenceMs` (400ms) -> throttled with 0 extra HTTP requests!
        clock.withLock { $0 += 0.1 } // 100ms < 400ms
        let throttledPartial = await client.route(
            VoiceRouterInput(state: .idle, speechConfirmed: false, text: "打开", liveSpeaker: .unknown)
        )
        XCTAssertEqual(throttledPartial.decision, .wait)
        XCTAssertEqual(throttledPartial.shortCircuitedReason, "cloud_cadence_throttle")
        XCTAssertEqual(SingleTrackCloudRouterHTTPProtocol.requestCount, 2, "Cadence throttle must not fire extra cloud HTTP request")

        // 4) Physical single-flight throttle: while request #3 is held in-flight, concurrent call
        //    returns `deterministicFallbackRoute(..., reason: "cloud_in_flight")` with 0 concurrent HTTP requests!
        clock.withLock { $0 += 1.0 }
        let inFlightSem = DispatchSemaphore(value: 0)
        let enteredRequest3 = DispatchSemaphore(value: 0)
        SingleTrackCloudRouterHTTPProtocol.reset { _ in
            enteredRequest3.signal()
            _ = inFlightSem.wait(timeout: .now() + 2.0)
            return .json(
                statusCode: 200,
                body: #"{"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.95},"is_cancel_or_correction":{"type":"noul","noul":0.01}},"usage":{"input_tokens":120,"output_tokens":2}}"#
            )
        }
        let flightTask = Task {
            await client.route(VoiceRouterInput(state: .idle, speechConfirmed: true, text: "打开计算器", liveSpeaker: .unknown))
        }
        XCTAssertEqual(enteredRequest3.wait(timeout: .now() + 2.0), .success)
        let concurrentVerdict = await client.route(
            VoiceRouterInput(state: .idle, speechConfirmed: true, text: "打开日历", liveSpeaker: .unknown)
        )
        XCTAssertEqual(concurrentVerdict.shortCircuitedReason, "fallback:cloud_in_flight")
        XCTAssertEqual(SingleTrackCloudRouterHTTPProtocol.requestCount, 1, "Single-flight guard must block overlapping cloud HTTP calls")
        inFlightSem.signal()
        let firstVerdict = await flightTask.value
        XCTAssertEqual(firstVerdict.decision, .run)
    }

    // MARK: - 15. P1 #7: CAM++ Cancellation Token on markSpeechStopped & Uncalibrated Zero-Copy Fast Path

    func testCAMPlusPlusZeroCopyUncalibratedFastPathAndActiveLiveEvalTokenIsolation() async {
        // Part A: Uncalibrated store (`!hasAnyPrototypes`) skips CAM++ backend completely (0 calls, 0 copy).
        let callCount = SharedLockedBox(0)
        let emptyStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-campp-empty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: emptyStoreURL) }
        let emptyStore = SpeakerProfileStore(storageURL: emptyStoreURL, loadFromDisk: false)
        XCTAssertFalse(emptyStore.hasAnyPrototypes)
        let emptyBackend = ClosureSpeakerEmbeddingBackend { _ in
            callCount.mutate { $0 += 1 }
            return self.makeUnitEmbedding(axis: 0)
        }
        let emptyTap = VoiceSpeakerAudioTap(
            engine: SpeakerEmbeddingEngine(backend: emptyBackend),
            profileStore: emptyStore,
            deviceBucketProvider: { .builtInMic }
        )
        emptyTap.markSpeechStarted(utteranceID: "u_uncal")
        emptyTap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 1200))
        await emptyTap.awaitLiveWindowEvaluationForTesting()
        XCTAssertEqual(callCount.value, 0, "Uncalibrated profile store (!hasAnyPrototypes) must skip live PCM copy & CAM++ inference")

        // Part B: Monotonic `activeLiveEvalToken` + synchronous `markSpeechStopped` cancellation:
        //         slow/cancelled u1 completing late MUST NEVER clear u2's `liveEvalInFlight` or overwrite u2's hint!
        let u1Entered = DispatchSemaphore(value: 0)
        let u1Release = DispatchSemaphore(value: 0)
        let ownerVec = makeUnitEmbedding(axis: 0)
        let otherVec = makeUnitEmbedding(axis: 1)
        let callIndex = OSAllocatedUnfairLock(initialState: 0)
        let tokenBackend = ClosureSpeakerEmbeddingBackend { _ in
            let idx = callIndex.withLock { val -> Int in
                val += 1
                return val
            }
            if idx == 1 {
                u1Entered.signal()
                _ = u1Release.wait(timeout: .now() + 2.0)
                return otherVec
            }
            return ownerVec
        }
        let calStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-campp-tok-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: calStoreURL) }
        let calStore = SpeakerProfileStore(storageURL: calStoreURL, loadFromDisk: false)
        XCTAssertTrue(calStore.enrollOwnerPrototype(embedding: ownerVec, deviceBucket: .builtInMic))
        XCTAssertTrue(calStore.hasAnyPrototypes)

        let clock = OSAllocatedUnfairLock(initialState: TimeInterval(700.0))
        let tap = VoiceSpeakerAudioTap(
            engine: SpeakerEmbeddingEngine(backend: tokenBackend),
            profileStore: calStore,
            nowProvider: { clock.withLock { $0 } },
            deviceBucketProvider: { .builtInMic }
        )

        tap.markSpeechStarted(utteranceID: "u1_slow")
        tap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 1100))
        XCTAssertEqual(u1Entered.wait(timeout: .now() + 2.0), .success)

        // Synchronously cancel u1 via `markSpeechStopped` and immediately start u2!
        tap.markSpeechStopped(utteranceID: "u1_slow", voicedDurationMs: 1100)
        clock.withLock { $0 += 1.0 }
        tap.markSpeechStarted(utteranceID: "u2_fast")
        tap.appendPCM24kChunk(makeVoicedPCM24k(durationMs: 1100))
        await tap.awaitLiveWindowEvaluationForTesting()
        XCTAssertEqual(tap.liveSpeakerHint(forUtteranceID: "u2_fast"), .owner)

        // Release cancelled u1 late -> u2's hint stays `.owner` and u1's cancelled live hint stays `.unknown`!
        u1Release.signal()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(tap.liveSpeakerHint(forUtteranceID: "u2_fast"), .owner)
    }

    // MARK: - 16. P1 #8: Shadow-Mode Isolation & Strict Bystander Privacy Telemetry

    @MainActor
    func testShadowModeIsolationAndBystanderPrivacyTelemetry() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-shadow-privacy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let router = ScriptedVoiceRouter { input in
            if input.text.contains("敏感旁观闲聊") {
                return VoiceRouterVerdict(decision: .ambient, probabilities: [.ambient: 0.95], latencyMs: 10.0)
            }
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.97], latencyMs: 10.0)
        }

        // Default `.shadow` mode (`SKYDIVE_SPEAKER_ADMISSION_MODE=shadow`), WITH `keepText == true`!
        let cfg = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_SPEAKER_ADMISSION_MODE": "shadow",
            "SKYDIVE_TELEMETRY_KEEP_TEXT": "1",
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL, asyncIOOverride: false)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 850) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        session.frontmostWindowIDProviderForTesting = { _ in 8501 }
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // 1) Even if override reports `.other`, `.shadow` mode MUST NOT hard-short-circuit `.other`!
        session.liveSpeakerHintOverrideForTesting = { _, _ in .other }
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_sh_1")
        let ranInShadow = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(ranInShadow, "Shadow mode must NEVER hard-short-circuit .other")
        XCTAssertEqual(router.recordedInputs.last?.liveSpeaker, .unknown)

        // Finish turn 1, then route an `.ambient` remark and verify:
        //  (a) `.shadow` mode does NOT inject `[Recent ambient]` into Tier-2 on the next `.run`!
        //  (b) JSONL telemetry NEVER persists raw `.ambient` `text_preview` even when `keepText == true`!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let idle = await waitUntil { !session.singleTrackPlan.isActive }
        XCTAssertTrue(idle)

        session.dispatchEventForTesting(.userTranscript("敏感旁观闲聊内容", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_sh_amb")
        await session.awaitVoiceRouterDrainForTesting()
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_sh_2")
        let sent2 = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(sent2)
        let rawTurn2 = await transport.userTexts.last?.text
        let turn2 = try XCTUnwrap(rawTurn2)
        XCTAssertFalse(turn2.contains("[Recent ambient]"), "Shadow mode must NOT inject [Recent ambient] into Tier-2 without active admission mode")

        telemetry.flush()
        let events = try readEvents(at: eventsURL)
        let ambientEvent = try XCTUnwrap(events.first {
            ($0["name"] as? String) == "voice.router_decision" && ($0["decision"] as? String) == "ambient"
        })
        XCTAssertNil(ambientEvent["text_preview"], "Raw .ambient text_preview must NEVER be persisted in telemetry even when keepText == true")
        XCTAssertEqual(ambientEvent["text_chars"] as? Int, "敏感旁观闲聊内容".count)

        // 2) Confirm Gate `action_review.voice_ignored_far_field` gates `text_preview` behind `telemetry.keepText == false`!
        let quietEventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-farfield-privacy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: quietEventsURL) }
        let noTextCfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"])
        let noTextTelemetry = TelemetryLogger(
            config: noTextCfg,
            enabledOverride: true,
            keepTextOverride: false,
            eventsFileURL: quietEventsURL,
            asyncIOOverride: false
        )
        let quietSession = DesktopSession(
            state: AppState(),
            config: noTextCfg,
            realtime: SharedMockRealtimeTransport(),
            telemetry: noTextTelemetry,
            environment: DesktopEnvironment(captureFrame: { _ in frame }, postActionSleep: { _ in }),
            physicalMonitor: makeIsolatedPhysicalMonitor()
        )
        defer { quietSession.interrupt(playCue: false) }
        _ = try quietSession.appSession.startConfirmReview(
            durationMs: 10_000,
            screenPoint: CGPoint(x: 100, y: 100),
            mode: .hardApproval,
            turnEpoch: quietSession.turnEpoch,
            actionSummary: "Send",
            targetBundleID: "com.apple.mail",
            targetWindowID: 1,
            nowMonotonic: 10.0
        )
        let farField = SpeechUtteranceMetrics(peakRMS: 0.004, meanRMS: 0.002, speechDurationMs: 300, frameCount: 8)
        quietSession.dispatchEventForTesting(.userTranscript("确认发送秘密内容", isFinal: true, utteranceMetrics: farField), telemetryUtteranceID: "u_ff")
        await quietSession.awaitVoiceRouterDrainForTesting()
        noTextTelemetry.flush()
        let quietEvents = try readEvents(at: quietEventsURL)
        let farFieldEv = try XCTUnwrap(quietEvents.first { ($0["name"] as? String) == "action_review.voice_ignored_far_field" })
        XCTAssertNil(farFieldEv["text_preview"], "action_review.voice_ignored_far_field must gate text_preview behind telemetry.keepText")
        XCTAssertEqual(farFieldEv["text_chars"] as? Int, "确认发送秘密内容".count)
    }

    // MARK: - 17. Restored Contract #184: Unconfirmed Live Partial Blocks Irreversible Hotkeys, Chat/WebForm Enter, Embedded Newline & Exempts Browser URL Bar

    @MainActor
    func testRestoredIssue184UnconfirmedLivePartialBlocksIrreversibleAndChatEnterWhileExemptingBrowserURLBar() async throws {
        _ = NSApplication.shared
        let frame = try makeFrame()

        struct UnconfirmedCommitCase {
            let uid: String
            let appName: String
            let bundleID: String
            let pid: pid_t
            let ax: KeyboardAXFocusContext
            let commandLine: String
            let expectedBlockedRuleID: String?
        }

        let cases: [UnconfirmedCommitCase] = [
            // 1) Teams Cmd+Return irreversible send hotkey -> BLOCKED!
            UnconfirmedCommitCase(
                uid: "u184_cmd_ret",
                appName: "Microsoft Teams",
                bundleID: "com.microsoft.teams2",
                pid: 910,
                ax: KeyboardAXFocusContext(axAvailable: true, focusedElementPID: 910, focusedElementBundleID: "com.microsoft.teams2", role: "AXTextArea", isEditable: true),
                commandLine: "press cmd+return",
                expectedBlockedRuleID: "comms_cmd_return_send"
            ),
            // 2) Teams bare Return in chat AXTextArea -> BLOCKED!
            UnconfirmedCommitCase(
                uid: "u184_teams_enter",
                appName: "Microsoft Teams",
                bundleID: "com.microsoft.teams2",
                pid: 911,
                ax: KeyboardAXFocusContext(axAvailable: true, focusedElementPID: 911, focusedElementBundleID: "com.microsoft.teams2", role: "AXTextArea", isEditable: true),
                commandLine: "press return",
                expectedBlockedRuleID: "early_partial_comms_bare_enter"
            ),
            // 3) Chrome in-page AXTextArea bare Return -> BLOCKED!
            UnconfirmedCommitCase(
                uid: "u184_chrome_form",
                appName: "Google Chrome",
                bundleID: "com.google.Chrome",
                pid: 913,
                ax: KeyboardAXFocusContext(axAvailable: true, focusedElementPID: 913, focusedElementBundleID: "com.google.Chrome", role: "AXTextArea", isEditable: true, identifierOrLabel: "Compose message"),
                commandLine: "press return",
                expectedBlockedRuleID: "early_partial_web_form_bare_enter"
            ),
            // 5) Safari URL bar AXTextField exemption -> ALLOWED!
            UnconfirmedCommitCase(
                uid: "u184_safari_url",
                appName: "Safari",
                bundleID: "com.apple.Safari",
                pid: 914,
                ax: KeyboardAXFocusContext(axAvailable: true, focusedElementPID: 914, focusedElementBundleID: "com.apple.Safari", role: "AXTextField", isEditable: true, identifierOrLabel: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"),
                commandLine: "press return",
                expectedBlockedRuleID: nil
            ),
        ]

        for tc in cases {
            let (state, cleanup) = try makeIsolatedState()
            defer { cleanup() }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-184-\(tc.uid)-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: url) }
            let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"])
            let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: url, asyncIOOverride: false)
            let transport = SharedMockRealtimeTransport()
            let router = ScriptedVoiceRouter { _ in
                VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.96], latencyMs: 5.0)
            }
            let session = DesktopSession(
                state: state,
                config: cfg,
                realtime: transport,
                telemetry: telemetry,
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: tc.appName, bundleID: tc.bundleID, pid: tc.pid) },
                    postActionSleep: { _ in }
                ),
                physicalMonitor: makeIsolatedPhysicalMonitor(),
                voiceRouter: router
            )
            defer { session.interrupt(playCue: false) }
            session.frontmostWindowIDProviderForTesting = { _ in 9100 }
            session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
                observeTarget: {
                    KeyboardTargetSnapshot(
                        process: KeyboardProcessIdentity(pid: tc.pid, bundleID: tc.bundleID, appName: tc.appName),
                        windowID: 9100,
                        axContext: tc.ax,
                        focusGeneration: 1
                    )
                },
                focusGeneration: { 1 },
                isProcessAlive: { _ in true },
                isSecureInputActive: { false },
                isComposerFocused: { false },
                spotlightSnapshot: { .init() }
            )
            let executed = SharedLockedBox<[SkydiveAppEvent.Command.Kind]>([])
            session.executeCommandOverrideForTesting = { cmd in
                executed.mutate { $0.append(cmd.kind) }
                return DesktopInput.CompletedCommand(command: cmd, summary: "executed \(cmd.kind.rawValue)", postedEvents: 2)
            }
            state.isVoiceActive = true
            state.phase = .listening

            // Unconfirmed live partial `.run` dispatches Turn 1 (`speechConfirmed == false`).
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: tc.uid)
            session.dispatchEventForTesting(.userTranscript("切到窗口操作", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: tc.uid)
            let sent = await waitUntil { await transport.userTexts.count == 1 }
            XCTAssertTrue(sent, tc.uid)
            XCTAssertFalse(session.singleTrackPlan.speechConfirmed, tc.uid)

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("\(tc.commandLine)\nstop\n"))
            session.dispatchEventForTesting(.responseDone)

            if let expectedRuleID = tc.expectedBlockedRuleID {
                let blockedLogged = await waitUntil {
                    telemetry.flush()
                    return (try? self.readEvents(at: url))?.contains {
                        ($0["name"] as? String) == "voice.unconfirmed_commit_blocked"
                            && ($0["rule_id"] as? String) == expectedRuleID
                    } == true
                }
                XCTAssertTrue(blockedLogged, "Expected voice.unconfirmed_commit_blocked(\(expectedRuleID)) for \(tc.uid)")
                XCTAssertTrue(executed.value.isEmpty, "Blocked commit for \(tc.uid) must execute 0 OS commands")
            } else {
                let allowedRan = await waitUntil { executed.value.contains(.press) }
                XCTAssertTrue(allowedRan, "Browser URL bar exemption must allow bare Return for \(tc.uid)")
            }
        }

        // Also directly assert embedded LF/CRLF in structured `Command(kind: .text, text: "hello\n")`!
        let lfTeamsCtx = ActionSafetyEvaluationContext(
            command: SkydiveAppEvent.Command(kind: .text, text: "hello\n"),
            frontmostBundleID: "com.microsoft.teams2",
            frontmostAppName: "Microsoft Teams",
            frontmostPID: 912,
            focusedAXRole: "AXTextArea",
            focusedAXIsEditable: true
        )
        XCTAssertEqual(
            ActionSafetyPolicy.evaluateEarlyPartialIrreversibleCommit(context: lfTeamsCtx)?.ruleID,
            "early_partial_comms_bare_enter"
        )
        let crlfChromeCtx = ActionSafetyEvaluationContext(
            command: SkydiveAppEvent.Command(kind: .text, text: "hello\r\n"),
            frontmostBundleID: "com.google.Chrome",
            frontmostAppName: "Google Chrome",
            frontmostPID: 913,
            focusedAXRole: "AXTextArea",
            focusedAXIsEditable: true,
            focusedAXIdentifierOrLabel: "Compose message"
        )
        XCTAssertEqual(
            ActionSafetyPolicy.evaluateEarlyPartialIrreversibleCommit(context: crlfChromeCtx)?.ruleID,
            "early_partial_web_form_bare_enter"
        )
        let lfSafariURLCtx = ActionSafetyEvaluationContext(
            command: SkydiveAppEvent.Command(kind: .text, text: "https://example.com\n"),
            frontmostBundleID: "com.apple.Safari",
            frontmostAppName: "Safari",
            frontmostPID: 914,
            focusedAXRole: "AXTextField",
            focusedAXIsEditable: true,
            focusedAXIdentifierOrLabel: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
        )
        XCTAssertNil(
            ActionSafetyPolicy.evaluateEarlyPartialIrreversibleCommit(context: lfSafariURLCtx),
            "Browser URL bar must remain exempt for embedded newline navigation"
        )
    }

    // MARK: - 18. Restored Contract #185: Real ResponsesClient Live Partial Tier-1/2 Isolation

    @MainActor
    func testRestoredIssue185LivePartialRealRequestTier1ImmutabilityAndTier2Header() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://unit-test.openai.azure.com/",
            "AZURE_OPENAI_API_KEY": "test-responses-key",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
        ])
        let capturedBodies = SharedLockedBox<[[String: Any]]>([])
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "single-track-185",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-responses-key"] },
            streamExecutorOverride: { req in
                if let data = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    capturedBodies.mutate { $0.append(obj) }
                }
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_185"}}

                    event: response.output_text.delta
                    data: {"type":"response.output_text.delta","delta":"stop\\n"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_185","status":"completed"}}

                    """
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let router = ScriptedVoiceRouter { _ in
            VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.97], latencyMs: 8.0)
        }
        let frame = try makeFrame()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 920) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_185")
        session.dispatchEventForTesting(
            .userTranscript("打开 Safari 搜一下明天的天气，然后", isFinal: false, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_185"
        )
        let sent = await waitUntil { capturedBodies.value.count == 1 }
        XCTAssertTrue(sent)

        let body = try XCTUnwrap(capturedBodies.value.first)
        let tier1Instructions = (body["instructions"] as? String) ?? ""
        XCTAssertFalse(tier1Instructions.contains("[Live partial"), "Tier-1 system prompt must remain byte-immutable")

        let inputItems = (body["input"] as? [[String: Any]]) ?? []
        let userText = inputItems.flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        XCTAssertTrue(userText.contains(DesktopSession.livePartialTier2Header), "Live partial turn must include Tier-2 [Live partial ...] header")
        XCTAssertTrue(userText.contains("打开 Safari 搜一下明天的天气，然后"))
    }

    // MARK: - 19. Round-2 #1: Stale Idle .stop vs Newly Started Turn + BrakeVoice Re-Drains Preserved Younger Feed

    @MainActor
    func testStaleIdleStopNeverKillsNewTurnAndBrakeVoiceRedrainsPreservedYoungerFeed() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let idleStopGate = SharedLockedBox<CheckedContinuation<VoiceRouterVerdict, Never>?>(nil)
        let runningStopGate = SharedLockedBox<CheckedContinuation<VoiceRouterVerdict, Never>?>(nil)

        let router = ScriptedVoiceRouter { input in
            if input.state == .idle && input.text == "停旧空闲" {
                return await withCheckedContinuation { cont in idleStopGate.value = cont }
            }
            if input.state == .running && input.text == "慢停当前" {
                return await withCheckedContinuation { cont in runningStopGate.value = cont }
            }
            return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.97], latencyMs: 5.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 930) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Part A: Async `.stop` routed during `.idle` MUST NOT kill a brand-new turn started while awaiting!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_idle_stop")
        session.dispatchEventForTesting(.userTranscript("停旧空闲", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_idle_stop")
        let idleGateArmed = await waitUntil { idleStopGate.value != nil }
        XCTAssertTrue(idleGateArmed)

        // Brand-new turn starts while `.idle` router call is still in-flight (bumping `turnEpoch`).
        session.submitTextPrompt("Keep running new turn")
        let newTurnSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(newTurnSent)
        let protectedEpoch = session.turnEpoch

        // Stale `.idle` `.stop` resolves late -> MUST be retired by unconditional `turnEpoch != preAwaitEpoch` guard!
        idleStopGate.value?.resume(returning: VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 0.99], latencyMs: 12.0))
        idleStopGate.value = nil
        await session.awaitVoiceRouterDrainForTesting()
        XCTAssertTrue(session.singleTrackPlan.isActive, "Stale .idle .stop must NEVER kill a newly started turn")
        XCTAssertEqual(session.turnEpoch, protectedEpoch)
        let cancelsAfterStaleIdleStop = await transport.cancelResponseCount
        XCTAssertEqual(cancelsAfterStaleIdleStop, 0)

        // Part B: Async `.stop` while `running` + younger Final arriving in `transcriptFeed` while awaiting ->
        // `brakeVoice` stops the old turn, restores younger `preservedFeed`, AND immediately re-drains it!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_slow_stop")
        session.dispatchEventForTesting(.userTranscript("慢停当前", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_slow_stop")
        let runGateArmed = await waitUntil { runningStopGate.value != nil }
        XCTAssertTrue(runGateArmed)

        // Younger Final arrives while `u_slow_stop` is awaiting the router.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_younger_run")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_younger_run")

        // Now `u_slow_stop` returns `.stop` -> stops Turn 1 and MUST immediately drain younger "打开计算器" as Turn 2!
        runningStopGate.value?.resume(returning: VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 0.99], latencyMs: 12.0))
        runningStopGate.value = nil

        let youngerDispatched = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(youngerDispatched, "Preserved younger Final must be immediately re-drained after brakeVoice (never stranded)")
        let rawTurn2 = await transport.userTexts.last?.text
        XCTAssertTrue(rawTurn2?.contains("打开计算器") == true)
    }

    // MARK: - 20. Round-2 #2: Post-speechStopped Partial Revision (Alice -> speechStopped -> Bob) Rejects Late Alice

    @MainActor
    func testPostSpeechStoppedPartialRevisionInvalidatesStalePreStopFeedRevision() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let aliceGate = SharedLockedBox<CheckedContinuation<VoiceRouterVerdict, Never>?>(nil)

        let router = ScriptedVoiceRouter { input in
            if input.text == "Search Alice" && !input.speechConfirmed {
                return await withCheckedContinuation { cont in aliceGate.value = cont }
            }
            if input.speechConfirmed {
                return VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.98], latencyMs: 5.0)
            }
            return VoiceRouterVerdict(decision: .wait, probabilities: [.wait: 0.9], latencyMs: 5.0)
        }

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_KV_WARMUP": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 931) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor(),
            voiceRouter: router
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // 1) Pre-stop partial "Search Alice" starts async router evaluation at revision R1.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_ab")
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_ab")
        let gateArmed = await waitUntil { aliceGate.value != nil }
        XCTAssertTrue(gateArmed)
        let preStopRevision = session.transcriptFeed.revision

        // 2) `speechStopped` fires, then revised post-stop partial "Search Bob" arrives BEFORE Final!
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_ab")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: false, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_ab")
        XCTAssertEqual(session.transcriptFeed.text, "Search Bob", "Post-speechStopped revision must update feed text")
        XCTAssertGreaterThan(session.transcriptFeed.revision, preStopRevision, "Post-speechStopped revision must bump feed revision")

        // 3) Stale async `.run` for "Search Alice" resolves late -> MUST be rejected (0 dispatches of Alice)!
        aliceGate.value?.resume(returning: VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.99], latencyMs: 15.0))
        aliceGate.value = nil
        await session.awaitVoiceRouterDrainForTesting()
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countAfterLateAlice = await transport.userTexts.count
        XCTAssertEqual(countAfterLateAlice, 0, "Stale pre-stop 'Search Alice' .run must be rejected after post-stop 'Search Bob' bumped revision")

        // 4) Authoritative Final "Search Bob" arrives -> dispatches cleanly!
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_ab")
        let bobSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(bobSent)
        let rawBob = await transport.userTexts.first?.text
        XCTAssertTrue(rawBob?.contains("Search Bob") == true)
        XCTAssertFalse(rawBob?.contains("Search Alice") == true)
    }

    // MARK: - 21. Round-2 #3 & #4: Disabled-Sidecar Running Final Routes Non-Preemptive .run + Ignored-Voice Privacy Gate

    @MainActor
    func testDisabledSidecarRunningFinalRoutesRunPreservingInFlightSSEAndBargeInIgnoredPrivacyGate() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-bargein-privacy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let transport = SharedMockRealtimeTransport()
        let frame = try makeFrame()
        let cfg = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_CLOUD_DECISION_MODE": "off",
        ])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: false,
            eventsFileURL: eventsURL,
            asyncIOOverride: false
        )

        // No `voiceRouter:` override and `SKYDIVE_CLOUD_DECISION_MODE=off` -> exercises real disabled fallback!
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 932) },
                postActionSleep: { _ in }
            ),
            physicalMonitor: makeIsolatedPhysicalMonitor()
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        state.phase = .listening

        // Turn 1 starts in idle.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_off_1")
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_off_1")
        let s1 = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(s1)
        session.dispatchEventForTesting(.responseCreated)
        let activeEpoch = session.turnEpoch

        // 1) Low-energy ignored barge-in (`voice.barge_in_ignored`) MUST gate `text_preview` behind `keepText == false`!
        let farField = SpeechUtteranceMetrics(peakRMS: 0.020, meanRMS: 0.015, speechDurationMs: 400, frameCount: 10)
        session.dispatchEventForTesting(.userTranscript("旁边秘密对话内容", isFinal: true, utteranceMetrics: farField), telemetryUtteranceID: "u_off_ign")
        telemetry.flush()
        let events = try readEvents(at: eventsURL)
        let ignoredEv = try XCTUnwrap(events.first { ($0["name"] as? String) == "voice.barge_in_ignored" })
        XCTAssertNil(ignoredEv["text_preview"], "voice.barge_in_ignored must gate text_preview behind telemetry.keepText")
        XCTAssertEqual(ignoredEv["text_chars"] as? Int, "旁边秘密对话内容".count)

        // 2) Substantive non-brake Final "再打开 Safari" during `running` under `mode == .off` ->
        //    routes `.run` (NEVER aborts/cancels in-flight SSE, preserves epoch, marks goal dirty,
        //    and drains cleanly once Round 1 completes!).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_off_2")
        session.dispatchEventForTesting(.userTranscript("再打开 Safari", isFinal: true, utteranceMetrics: nearFieldMetrics()), telemetryUtteranceID: "u_off_2")
        XCTAssertEqual(session.turnEpoch, activeEpoch, "Disabled-sidecar .running .run must NEVER preempt or bump turnEpoch")
        let cancelsMidTurn = await transport.cancelResponseCount
        XCTAssertEqual(cancelsMidTurn, 0, "Disabled-sidecar .running .run must NEVER cancel in-flight SSE stream")
        XCTAssertTrue(session.singleTrackPlan.isDirty)
        XCTAssertTrue(session.singleTrackPlan.activeGoal.contains("打开备忘录"))
        XCTAssertTrue(session.singleTrackPlan.activeGoal.contains("再打开 Safari"))

        // Round 1 finishes -> single-flight `drain()` automatically dispatches complete updated goal!
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let drained = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(drained, "Single-flight drain() must dispatch follow-up addition when disabled-sidecar turn finishes")
        let rawDrained = await transport.userTexts.last?.text
        XCTAssertTrue(rawDrained?.contains("再打开 Safari") == true)
    }
}

// MARK: - Deterministic Cloud Router HTTP Protocol Stub

private final class SingleTrackCloudRouterHTTPProtocol: URLProtocol, @unchecked Sendable {
    enum StubResponse: Sendable {
        case json(statusCode: Int, body: String)
    }

    private static let lock = NSLock()
    private static var handler: (@Sendable (URLRequest) -> StubResponse)?
    private static var _requestCount: Int = 0

    static var requestCount: Int {
        lock.withLock { _requestCount }
    }

    static func reset(handler: @escaping @Sendable (URLRequest) -> StubResponse) {
        lock.withLock {
            _requestCount = 0
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: (@Sendable (URLRequest) -> StubResponse)? = Self.lock.withLock {
            Self._requestCount += 1
            return Self.handler
        }
        guard let currentHandler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            switch currentHandler(self.request) {
            case .json(let statusCode, let body):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(body.utf8))
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {}
}
