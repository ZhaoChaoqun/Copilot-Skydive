import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles for WAVE PR-5 Hardening

private final class HardeningClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: CFAbsoluteTime

    init(start: CFAbsoluteTime = 1_000.0) {
        self._now = start
    }

    var now: CFAbsoluteTime {
        lock.withLock { _now }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { _now += seconds }
    }
}

private final class HardeningDecisionDispatchProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let json = #"{"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.9965},"is_cancel_or_correction":{"type":"noul","noul":0.0002}},"usage":{"input_tokens":10,"output_tokens":2}}"#
        let data = Data(json.utf8)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://unit-test.services.ai.azure.com")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor HardeningSpeculativeTransport: RealtimeTransport {
    struct SentTurn: Sendable {
        let text: String
        let attachedJPEGs: [Data]
    }

    nonisolated var supportsSpeculativeResponses: Bool { true }
    private var contextualHandler: (@Sendable (RealtimeEvent, UInt64?, String?) -> Void)?
    private var nextGeneration: UInt64 = 1
    private(set) var sentTurns: [SentTurn] = []
    private(set) var speculativeStarts: [String] = []
    private(set) var speculativeDiscards: Int = 0
    private var activeSpeculative: [UUID: (text: String, deltas: [String])] = [:]
    private var nextSpecDeltas: [String] = ["stop\n"]

    func setNextSpeculativeDeltas(_ deltas: [String]) {
        nextSpecDeltas = deltas
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        contextualHandler = { event, _, _ in handler(event) }
    }

    func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async {
        contextualHandler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTurns.append(SentTurn(text: text, attachedJPEGs: attachedJPEG.map { [$0] } ?? []))
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws {
        sentTurns.append(SentTurn(text: text, attachedJPEGs: attachedImages.map(\.jpegData)))
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}

    func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        true
    }

    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        if let attempt, !attempt.tryMarkDispatched() { return nil }
        let id = UUID()
        speculativeStarts.append(text)
        activeSpeculative[id] = (text: text, deltas: nextSpecDeltas)
        return id
    }

    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        guard let entry = activeSpeculative.removeValue(forKey: id) else {
            return .failed(reason: "missing")
        }
        let gen = nextGeneration
        nextGeneration += 1
        return .promoted(
            SpeculativePromotionSnapshot(
                id: id,
                receivedResponseCreated: true,
                bufferedDeltas: entry.deltas,
                fullAssistantTextIfNoDeltas: nil,
                isCompleted: true,
                responseGeneration: gen,
                completedUsage: nil
            )
        )
    }

    func discardSpeculativeResponse(id: UUID) async {
        activeSpeculative.removeValue(forKey: id)
        speculativeDiscards += 1
    }
}

// MARK: - WAVE PR-5: Voice, Prompt & Session Hardening Tests (#146, #145, #105, #102, #73, #76)

final class VoicePromptSessionHardeningTests: XCTestCase {

    private func makeTaggedFrame(tagByte: UInt8, capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> CapturedFrame {
        let base = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720,
            fillLuma: tagByte
        )
        let taggedJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, tagByte, tagByte, 0xFF, 0xD9])
        return CapturedFrame(
            cgImage: base.cgImage,
            jpegData: taggedJPEG,
            geometry: base.geometry,
            thumbnail: base.thumbnail,
            capturedAt: capturedAt,
            capturedAtMonotonic: ProcessInfo.processInfo.systemUptime
        )
    }

    private func nearFieldMetrics(peak: Double = 0.06) -> SpeechUtteranceMetrics {
        SpeechUtteranceMetrics(peakRMS: peak, meanRMS: peak * 0.65, speechDurationMs: 280, frameCount: 7)
    }

    private func readJSONLRecords(from url: URL) throws -> [[String: Any]] {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    // MARK: - Issue #146: Disable blanket VAD voiceHold by default

    func testEnvConfigVoiceHoldEnabledDefaultsFalseAndParsesOptIn() {
        XCTAssertFalse(EnvConfig(values: [:]).voiceHoldEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VOICE_HOLD_ENABLED": "0"]).voiceHoldEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VOICE_HOLD_ENABLED": "false"]).voiceHoldEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_VOICE_HOLD_ENABLED": "1"]).voiceHoldEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_VOICE_HOLD_ENABLED": "true"]).voiceHoldEnabled)
    }

    @MainActor
    func testDefaultVoiceHoldDisabledAllowsMidSpeechClickAndSpotlightEnterWhilePreservingFastBrakeAndSteering() async throws {
        _ = NSApplication.shared
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let frame = makeTaggedFrame(tagByte: 40)
        let state = AppState()
        state.isVoiceActive = true

        // Default config: SKYDIVE_VOICE_HOLD_ENABLED omitted -> defaults to false.
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "com.test.editor", pid: 400) },
                clickAction: { _, btn, _, _ in actions.mutate { $0.append("click:\(btn)") } },
                textAction: { text in actions.mutate { $0.append("text:\(text)") }; return (true, nil) },
                pressKeysAction: { key, _ in actions.mutate { $0.append("press:\(key)") }; return true },
                postActionSleep: { _ in },
                symbolicShortcut: { name in actions.mutate { $0.append("hotkey:\(name)") }; return (true, "ok") }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.frontmostWindowIDProviderForTesting = { _ in 4001 }
        session.activeDisplayIDProviderForTesting = { CGMainDisplayID() }

        XCTAssertFalse(session.config.voiceHoldEnabled)

        session.dispatchEventForTesting(.userTranscript("Open app and click", isFinal: true), telemetryUtteranceID: "u1")
        let started = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.responseCreated)

        // User starts speaking Clause 2 mid-turn -> MUST NOT arm voiceHold by default!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u2")
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)
        XCTAssertFalse(session.executionPermit.isHeld)

        // Mid-speech left-click AND Spotlight Enter BOTH proceed immediately without freezing!
        session.dispatchEventForTesting(.assistantTextDelta("click\nhotkey spotlight\ntext App\npress enter\n"))
        let executed = await waitUntil {
            actions.value == ["click:left", "hotkey:spotlight", "text:App", "press:enter"]
        }
        XCTAssertTrue(executed, "Default voiceHold=false must not freeze mid-speech click or Spotlight enter; got \(actions.value)")

        // speechStopped during active turn also must not arm voiceHold when disabled.
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u2")
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)
        XCTAssertFalse(session.executionPermit.isHeld)

        // SteeringInbox still steers seamlessly on non-brake Final!
        session.dispatchEventForTesting(
            .userTranscript("改成蓝色", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u2"
        )
        let steered = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(steered, "SteeringInbox must remain 100% intact when voiceHold is disabled")

        // <40ms partial Fast Brake STILL revokes ExecutionPermit immediately!
        session.dispatchEventForTesting(.responseCreated)
        let permitBeforeBrake = session.executionPermit
        let t0 = ProcessInfo.processInfo.systemUptime
        session.dispatchEventForTesting(
            .userTranscript("别发", isFinal: false, utteranceMetrics: nearFieldMetrics(peak: 0.020)),
            telemetryUtteranceID: "u3"
        )
        let brakeMs = (ProcessInfo.processInfo.systemUptime - t0) * 1_000.0
        XCTAssertTrue(permitBeforeBrake.isRevoked, "Partial Fast Brake must still revoke permit immediately")
        XCTAssertLessThan(brakeMs, 40.0)
    }

    @MainActor
    func testDefaultVoiceHoldDisabledStillResolvesPendingBargeInUIDOnInterruptSoDelayedFinalCannotRevive() async throws {
        _ = NSApplication.shared
        let transport = SharedMockRealtimeTransport()
        let actions = SharedLockedBox<[String]>([])
        let frame = makeTaggedFrame(tagByte: 42)
        let state = AppState()
        state.isVoiceActive = true

        // Default config (`SKYDIVE_VOICE_HOLD_ENABLED=false`).
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "com.test.editor", pid: 401) },
                textAction: { text in actions.mutate { $0.append(text) }; return (true, nil) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.frontmostWindowIDProviderForTesting = { _ in 4010 }
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }

        XCTAssertFalse(session.config.voiceHoldEnabled)
        session.dispatchEventForTesting(.userTranscript("Active task A", isFinal: true), telemetryUtteranceID: "uA")
        let startedA = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(startedA)
        session.dispatchEventForTesting(.responseCreated)

        // Utterance B starts & stops during active Turn A with voiceHold disabled.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "uB")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "uB")
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)
        XCTAssertFalse(session.executionPermit.isHeld)

        // User interrupts (Double-Escape / interruptInternal(discardSpeechHolds: true)).
        session.interrupt(playCue: false)

        // Delayed Final for uB arrives AFTER interrupt -> MUST be ignored and NEVER revive execution!
        session.dispatchEventForTesting(
            .userTranscript("Delayed B command", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "uB"
        )
        try? await Task.sleep(nanoseconds: 60_000_000)
        let sentCount = await transport.userTexts.count
        XCTAssertEqual(sentCount, 1, "Delayed Final for interrupted barge-in utterance B must not revive execution")
    }

    // MARK: - Issue #145: Direct-Action First prompt + zero hold with default voiceHold=false

    func testSystemPromptDirectActionFirstRuleScrollSignAndZeroOpenApp() throws {
        let disallowedAppNames = ["Teams", "Slack", "Chrome", "Safari", "WeChat", "Discord", "2048"]
        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )
            XCTAssertTrue(
                prompt.contains("Direct action first (shortest visible path)"),
                "Expected Direct-Action First rule in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("If the target app, window, tab, list item, button, or input field is already active or clearly visible on screen, interact with it directly in the fewest steps"),
                "Expected universal shortest-visible-path guidance aligned with Dock guard in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("(and do not click the Dock unless the user asks)"),
                "Prompt must stay aligned with runtime Dock guard in \(format.rawValue) prompt"
            )
            XCTAssertFalse(
                prompt.contains("Dock icon"),
                "Prompt must not contradict runtime Dock guard by suggesting proactive Dock icon clicks"
            )
            XCTAssertFalse(
                prompt.contains("open_app"),
                "Prompt must NEVER introduce synthetic open_app OS-API shortcut"
            )
            XCTAssertTrue(
                prompt.contains("- scroll DY[,DX] (vertical DY first, integer pixels; DY > 0 scrolls down, DY < 0 scrolls up)"),
                "Prompt must document scroll space and DY sign convention"
            )
            for appName in disallowedAppNames {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(appName),
                    "Prompt must stay 100% app-agnostic (found \(appName))"
                )
            }
        }

        // Verify VirtualInput.makeScrollEvent matches the documented DY sign (`wheelY = -dy`).
        let scrollDown = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: 120, dx: 0))
        XCTAssertEqual(scrollDown.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -120)
        let scrollUp = try XCTUnwrap(VirtualInput.makeScrollEvent(dy: -120, dx: 0))
        XCTAssertEqual(scrollUp.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 120)
    }

    @MainActor
    func testDefaultVoiceHoldDisabledRunsSpotlightEnterThroughRealExecutorWhileYieldingAndRevokedStillBlock() async throws {
        _ = NSApplication.shared
        let transport = SharedMockRealtimeTransport()
        let frame = makeTaggedFrame(tagByte: 55)
        let state = AppState()
        state.isVoiceActive = true

        // Default config (`SKYDIVE_VOICE_HOLD_ENABLED=false`) + real CommandExecutor / VirtualInput.performOffMain!
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 700) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.commandExecutor.updateSettings(.init(postEvents: false))
        session.frontmostWindowIDProviderForTesting = { _ in 7001 }
        session.activeDisplayIDProviderForTesting = { CGMainDisplayID() }

        // 1. Mid-speech Spotlight launch executes immediately with zero voiceHold.
        session.dispatchEventForTesting(.userTranscript("Launch app", isFinal: true), telemetryUtteranceID: "u_init")
        let started = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.responseCreated)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mid")
        XCTAssertFalse(session.executionPermit.isHeld)
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)

        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Calendar\npress enter\n"))
        let spotlightDone = await waitUntil {
            session.effectLedger.confirmedExecutedDescriptions.contains("press enter")
        }
        XCTAssertTrue(
            spotlightDone,
            "With default voiceHold=false, Spotlight press enter must run immediately through real CommandExecutor; confirmed=\(session.effectLedger.confirmedExecutedDescriptions)"
        )

        // 2. `.yielding` and `.revoked` permit states STILL block `press enter` unconditionally!
        let yieldingPermit = ExecutionPermit()
        yieldingPermit.yieldPlan()
        XCTAssertTrue(yieldingPermit.blocksDispatch(commit: true))
        let revokedPermit = ExecutionPermit()
        revokedPermit.revoke()
        XCTAssertTrue(revokedPermit.blocksDispatch(commit: true))
        XCTAssertTrue(revokedPermit.blocksDispatch(commit: false))
    }

    // MARK: - Issue #105: 15s/30s TTL, admitted-partial anchoring, eager speculation pruning & privacy-safe telemetry

    func testUnactedVoiceFragmentBuffer15sDefault30sCapAndContinuousMonologueRetention() {
        XCTAssertEqual(UnactedVoiceFragmentBuffer.defaultMaxWindowSeconds, 15.0)
        XCTAssertEqual(UnactedVoiceFragmentBuffer.defaultMaxTotalRetentionSeconds, 30.0)

        // 1. Default 15s window preserves a 12s pause (which the old 10s TTL silently dropped).
        var defaultBuf = UnactedVoiceFragmentBuffer()
        XCTAssertNil(defaultBuf.record(fragment: "clause one", at: 100.0, now: 100.0, telemetryUtteranceID: "u01"))
        let composedAt12s = defaultBuf.composePrompt(latestVoice: "clause two", now: 112.0)
        XCTAssertEqual(composedAt12s.coalescedCount, 1)
        XCTAssertTrue(composedAt12s.prompt.contains("clause one"))

        // Idle gap > 15s evicts and returns privacy-safe eviction report.
        let eviction = defaultBuf.pruneExpired(now: 116.0)
        XCTAssertEqual(eviction?.evictedCount, 1)
        XCTAssertEqual(eviction?.reason, "ttl_expired")
        XCTAssertGreaterThanOrEqual(eviction?.oldestAgeMs ?? 0, 16_000.0)
        XCTAssertTrue(defaultBuf.isEmpty)

        // 2. Activity-anchored expiry retains continuous multi-clause speech past 15s up to 30s hard cap.
        var continuousBuf = UnactedVoiceFragmentBuffer()
        XCTAssertNil(continuousBuf.record(fragment: "part A", at: 200.0, now: 200.0, telemetryUtteranceID: "uA"))
        XCTAssertNil(continuousBuf.record(fragment: "part B", at: 210.0, now: 210.0, telemetryUtteranceID: "uB"))
        XCTAssertNil(continuousBuf.record(fragment: "part C", at: 220.0, now: 220.0, telemetryUtteranceID: "uC"))
        let composedAt25s = continuousBuf.composePrompt(latestVoice: "part D", now: 225.0)
        XCTAssertEqual(composedAt25s.coalescedCount, 3, "Continuous monologue within 30s cap must retain 25s-old part A")
        XCTAssertTrue(composedAt25s.prompt.contains("part A | part B | part C"))

        // Beyond 30s hard cap, part A (age 31s) is bounded-evicted while fresher part B/C remain!
        let hardCapEviction = continuousBuf.pruneExpired(now: 231.0)
        XCTAssertEqual(hardCapEviction?.evictedCount, 1)
        XCTAssertEqual(hardCapEviction?.reason, "max_retention_expired")
        XCTAssertEqual(continuousBuf.entries.map(\.text), ["part B", "part C"])

        // 3. P1-8: `record` uses the same retention rule as `pruneExpired`: when live buffer is active
        //    within `maxWindowSeconds`, recording middle fragment B(t=2) at t=18 (age 16s > 15s, <= 30s)
        //    MUST be accepted alongside older A(t=0) instead of dropping middle fragment B!
        var midBuf = UnactedVoiceFragmentBuffer()
        XCTAssertNil(midBuf.record(fragment: "A", at: 0.0, now: 0.0, telemetryUtteranceID: "uA"))
        midBuf.noteSpeechActivity(at: 10.0)
        midBuf.noteSpeechActivity(at: 16.0)
        XCTAssertNil(midBuf.record(fragment: "B", at: 2.0, now: 18.0, telemetryUtteranceID: "uB"))
        XCTAssertEqual(midBuf.entries.map(\.text), ["A", "B"])
    }

    @MainActor
    func testPreemptedNonPTTFinalInPTTModeIsNeverBufferedIntoUnactedVoiceBuffer() async throws {
        _ = NSApplication.shared
        let frame = makeTaggedFrame(tagByte: 88)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true
        state.voiceInteractionMode = .pushToTalk

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 802) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }

        // Utterance 1 starts WITHOUT PTT held, stops, and is preempted by Utterance 2 WITH PTT held.
        session.setPushToTalkActive(false)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_no_ptt")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_no_ptt")

        session.setPushToTalkActive(true)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_with_ptt")

        // Preempted non-PTT Final arrives -> MUST NOT enter unactedVoiceBuffer!
        session.dispatchEventForTesting(
            .userTranscript("unadmitted background speech", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_no_ptt"),
            telemetryUtteranceID: "u_no_ptt"
        )
        XCTAssertTrue(
            session.unactedVoiceBuffer.isEmpty,
            "Preempted utterance started without PTT must never be buffered into unactedVoiceBuffer"
        )

        // Genuine PTT Final arrives -> submits cleanly with ZERO hijacking from the non-PTT utterance!
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_with_ptt"),
            telemetryUtteranceID: "u_with_ptt"
        )
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent)
        let sentText = await transport.sentTurns[0].text
        XCTAssertTrue(sentText.contains("打开备忘录"))
        XCTAssertFalse(sentText.contains("unadmitted background speech"))
    }

    @MainActor
    func testExpiredUnactedFragmentsEagerlyPrunedBeforeSpeculationAndRawVADDoesNotExtendTTL() async throws {
        _ = NSApplication.shared
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-pr5-ttl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let clock = HardeningClock(start: 2_000.0)
        let transport = HardeningSpeculativeTransport()
        let frame = makeTaggedFrame(tagByte: 77)
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            ]),
            realtime: transport,
            telemetry: logger,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 801) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.monotonicNowProvider = { clock.now }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }

        let secretPhrase = "SECRET_PRIVATE_TRANSCRIPT_DO_NOT_LEAK_9981"

        // Preempted utterance A is deferred into unactedVoiceBuffer at t=2000.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_old")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_old")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_next")
        session.dispatchEventForTesting(
            .userTranscript(secretPhrase, isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "item_old"),
            telemetryUtteranceID: "u_old"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.count, 1)
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt, 2_000.0)

        // Raw VAD speechStarted at t=2008 (e.g. cough/noise with no admitted speech partial) MUST NOT extend lastActivityAt!
        clock.advance(seconds: 8.0)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_noise")
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt, 2_000.0, "Raw VAD speechStarted must not extend buffer TTL")

        // Admitted non-empty partial at t=2010 DOES extend lastActivityAt within the 15s window.
        clock.advance(seconds: 2.0) // t=2010
        session.dispatchEventForTesting(
            .stablePartialTranscript("Open calendar", utteranceMetrics: nearFieldMetrics(), itemID: "item_noise"),
            telemetryUtteranceID: "u_noise"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt, 2_010.0, "Admitted non-empty partial must extend activity anchor")

        // Advance +16.0s past t=2010 (now t=2026 -> idle gap 16s > 15s default TTL) and emit speechStopped WITHOUT
        // any preceding speechStarted prune -> maybeLaunchSpeculativeInference MUST eagerly prune independently!
        clock.advance(seconds: 16.0) // t=2026
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_noise")

        let specLaunched = await waitUntil { await transport.speculativeStarts.count == 1 }
        XCTAssertTrue(specLaunched, "maybeLaunchSpeculativeInference must independently prune expired fragments before gating")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)

        logger.flush()
        let records = try readJSONLRecords(from: eventsURL)
        let evictions = records.filter { ($0["name"] as? String) == "voice.unacted_fragment_evicted" }
        XCTAssertEqual(evictions.count, 1, "Must emit voice.unacted_fragment_evicted telemetry")
        let evt = try XCTUnwrap(evictions.first)
        XCTAssertEqual(evt["evicted_count"] as? Int, 1)
        let oldestAgeMs = (evt["oldest_age_ms"] as? Double) ?? Double(evt["oldest_age_ms"] as? Int ?? 0)
        XCTAssertGreaterThanOrEqual(oldestAgeMs, 26_000.0)

        // Verify privacy safety: eviction event JSON must NEVER contain raw spoken text.
        let evtData = try JSONSerialization.data(withJSONObject: evt)
        let evtString = String(data: evtData, encoding: .utf8) ?? ""
        XCTAssertFalse(evtString.contains(secretPhrase), "Eviction telemetry must never log raw text")

        let deferredSkips = records.filter {
            ($0["name"] as? String) == "speculative.skipped" && ($0["reason"] as? String) == "deferred_voice_fragments"
        }
        XCTAssertTrue(deferredSkips.isEmpty, "Expired fragments must not cause speculative.skipped(deferred_voice_fragments)")
    }

    // MARK: - Issue #102: Invalidate cached frames & pause voice turns while macOS screen is locked

    func testSecureInputFocusScreenLockDetectorEvaluatesSessionDictAndLoginwindow() {
        XCTAssertTrue(SecureInputFocus.isSessionDictionaryScreenLocked(["CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(SecureInputFocus.isSessionDictionaryScreenLocked(["CGSSessionScreenIsLocked": NSNumber(value: 1)]))
        XCTAssertFalse(SecureInputFocus.isSessionDictionaryScreenLocked(["CGSSessionScreenIsLocked": false]))
        XCTAssertFalse(SecureInputFocus.isSessionDictionaryScreenLocked(nil))

        XCTAssertTrue(SecureInputFocus.isLockScreenApp(AppIdentity(name: "loginwindow", bundleID: "com.apple.loginwindow", pid: 99)))
        XCTAssertTrue(SecureInputFocus.isLockScreenApp(AppIdentity(name: "loginwindow", bundleID: "", pid: 99)))
        XCTAssertFalse(SecureInputFocus.isLockScreenApp(AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100)))

        XCTAssertTrue(
            SecureInputFocus.isScreenLocked(
                sessionDictionaryProvider: { ["CGSSessionScreenIsLocked": true] },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100) }
            )
        )
        XCTAssertTrue(
            SecureInputFocus.isScreenLocked(
                sessionDictionaryProvider: { ["CGSSessionScreenIsLocked": false] },
                frontmostAppProvider: { AppIdentity(name: "loginwindow", bundleID: "com.apple.loginwindow", pid: 99) }
            )
        )
        XCTAssertFalse(
            SecureInputFocus.isScreenLocked(
                sessionDictionaryProvider: { ["CGSSessionScreenIsLocked": false] },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100) }
            )
        )
    }

    @MainActor
    func testScreenLockInvalidatesCachedFramesSkipsSpeculationBlocksVoiceTurnsAndCapturesFreshOnUnlock() async throws {
        _ = NSApplication.shared
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-pr5-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let preLockFrame = makeTaggedFrame(tagByte: 0x11)
        let postUnlockFrame = makeTaggedFrame(tagByte: 0xEE)
        let isLocked = SharedLockedBox(false)
        let frontApp = SharedLockedBox(AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 901))
        let captureCount = SharedLockedBox(0)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            ]),
            realtime: transport,
            telemetry: logger,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    captureCount.mutate { $0 += 1 }
                    return isLocked.value ? preLockFrame : (captureCount.value == 1 ? preLockFrame : postUnlockFrame)
                },
                frontmostAppProvider: { frontApp.value },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.screenLockStateProviderForTesting = { isLocked.value }
        session.frontmostWindowIDProviderForTesting = { _ in 9001 }
        session.activeDisplayIDProviderForTesting = { preLockFrame.geometry.displayID }

        // 1. Pre-lock speech onset populates prewarmedFrame + speechOnsetSnapshot with preLockFrame.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prelock")
        let prewarmed = await waitUntil { session.prewarmedFrame != nil && session.speechOnsetSnapshot?.prewarmedFrame != nil }
        XCTAssertTrue(prewarmed)
        session.latestFrame = preLockFrame

        // 2. macOS locks screen (both lock notification + loginwindow/isLocked).
        isLocked.value = true
        frontApp.value = AppIdentity(name: "loginwindow", bundleID: "com.apple.loginwindow", pid: 99)
        session.handleScreenLockStateChanged(locked: true)

        XCTAssertNil(session.prewarmedFrame, "Lock must invalidate prewarmedFrame")
        XCTAssertNil(session.latestFrame, "Lock must invalidate cached latestFrame")
        XCTAssertNil(session.speechOnsetSnapshot, "Lock must invalidate speechOnsetSnapshot")

        // 3. Voice speech/speculation/final while locked MUST NOT launch speculation or submit a turn!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_locked")
        session.dispatchEventForTesting(
            .stablePartialTranscript("打开备忘录", utteranceMetrics: nearFieldMetrics(), itemID: "item_locked"),
            telemetryUtteranceID: "u_locked"
        )
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_locked")
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "item_locked"),
            telemetryUtteranceID: "u_locked"
        )
        try? await Task.sleep(nanoseconds: 60_000_000)

        let turnsWhileLocked = await transport.sentTurns.count
        let specsWhileLocked = await transport.speculativeStarts.count
        XCTAssertEqual(turnsWhileLocked, 0, "Locked screen must drop/pause voice turn submissions")
        XCTAssertEqual(specsWhileLocked, 0, "Locked screen must skip speculative inference")

        logger.flush()
        let records = try readJSONLRecords(from: eventsURL)
        let blockedEvents = records.filter { ($0["name"] as? String) == "voice.turn_blocked_screen_locked" }
        XCTAssertFalse(blockedEvents.isEmpty, "Must emit voice.turn_blocked_screen_locked telemetry")

        // 4. Screen unlocks -> next voice turn MUST perform a fresh post-unlock capture (never stale preLockFrame!).
        isLocked.value = false
        frontApp.value = AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 901)
        session.handleScreenLockStateChanged(locked: false)

        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_unlocked"
        )
        let sentAfterUnlock = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sentAfterUnlock)
        let sentTurn = await transport.sentTurns[0]
        XCTAssertEqual(
            sentTurn.attachedJPEGs.first,
            postUnlockFrame.jpegData,
            "Post-unlock turn must attach a fresh post-unlock screenshot, never stale pre-lock JPEG"
        )
    }

    @MainActor
    func testLockedSpeechOnsetQuarantinesUIDSoDelayedPostUnlockFinalIsBlocked() async throws {
        _ = NSApplication.shared
        let isLocked = SharedLockedBox(true)
        let frame = makeTaggedFrame(tagByte: 0xAA)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 902) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.screenLockStateProviderForTesting = { isLocked.value }

        // Speech starts & stops while screen is locked -> UID quarantined as `.resolved`.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_captured_locked")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_captured_locked")

        // User unlocks the screen, THEN the delayed Final for the locked-screen utterance arrives.
        isLocked.value = false
        session.handleScreenLockStateChanged(locked: false)
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "item_locked_1"),
            telemetryUtteranceID: "u_captured_locked"
        )
        try? await Task.sleep(nanoseconds: 60_000_000)
        let countAfterQuarantined = await transport.sentTurns.count
        XCTAssertEqual(countAfterQuarantined, 0, "Final arriving after unlock for speech captured while locked must never execute")

        // A genuine new post-unlock utterance executes normally.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_fresh_unlocked")
        session.dispatchEventForTesting(
            .userTranscript("打开日历", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "item_fresh_1"),
            telemetryUtteranceID: "u_fresh_unlocked"
        )
        let freshSent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(freshSent)
    }

    @MainActor
    func testLivePartialWhileLockedBlocksLocalPrepAndCloudDecisionSidecar() async throws {
        _ = NSApplication.shared
        let isLocked = SharedLockedBox(true)
        let prepLaunchCount = SharedLockedBox(0)
        let cloudHeaderCalls = SharedLockedBox(0)
        let frame = makeTaggedFrame(tagByte: 0xBB)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let syntheticApp = InstalledAppRecord(
            canonicalName: "Notes",
            bundleID: "com.apple.Notes",
            appURL: URL(fileURLWithPath: "/System/Applications/Notes.app"),
            alternateNames: ["备忘录"]
        )
        let catalog = LocalInstalledAppCatalog(installedApps: [syntheticApp])
        let dispatcher = JevClauseDispatcher(catalog: catalog)
        let prepExecutor = LocalAppPrepExecutor(
            launcher: { _ in
                prepLaunchCount.mutate { $0 += 1 }
            },
            frontmostBundleIDProvider: { "com.apple.finder" }
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_JEV_MODE": "active",
            "SKYDIVE_JEV_PREP_ENABLED": "1",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_MIN_ELAPSED_MS": "0",
            "AZURE_OPENAI_ENDPOINT": "https://unit-test.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
        ])
        let sidecar = CloudDecisionSidecarClient(
            config: cfg,
            headersProviderOverride: {
                cloudHeaderCalls.mutate { $0 += 1 }
                return ["api-key": "test-key"]
            }
        )
        let mono = HardeningClock(start: 100.0)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 903) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: dispatcher,
            localAppPrepExecutor: prepExecutor,
            cloudDecisionSidecar: sidecar
        )
        defer { session.interrupt(playCue: false) }
        session.monotonicNowProvider = { mono.now }
        session.screenLockStateProviderForTesting = { isLocked.value }

        // Dispatch speechStarted + multiple live/stable partials spanning >250ms while locked.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_lock_partial")
        session.dispatchEventForTesting(
            .userTranscript("打开 Notes，帮我写一条备忘", isFinal: false, utteranceMetrics: nearFieldMetrics(), itemID: "it_lp"),
            telemetryUtteranceID: "u_lock_partial"
        )
        mono.advance(seconds: 0.4)
        session.dispatchEventForTesting(
            .userTranscript("打开 Notes，帮我写一条备忘", isFinal: false, utteranceMetrics: nearFieldMetrics(), itemID: "it_lp"),
            telemetryUtteranceID: "u_lock_partial"
        )
        session.dispatchEventForTesting(
            .stablePartialTranscript("打开 Notes，帮我写一条备忘", utteranceMetrics: nearFieldMetrics(), itemID: "it_lp"),
            telemetryUtteranceID: "u_lock_partial"
        )
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(prepLaunchCount.value, 0, "Live partials while locked must NEVER trigger Layer-0 local PREP")
        XCTAssertEqual(cloudHeaderCalls.value, 0, "Live partials while locked must NEVER trigger Layer-1 cloud Decision")
    }

    @MainActor
    func testScreenLockAndUnlockInvalidateSecondaryDisplayThumbnailsAndClearUnactedVoiceBuffer() async throws {
        _ = NSApplication.shared
        let frame = makeTaggedFrame(tagByte: 0xCC)
        let secondaryDisplayID: CGDirectDisplayID = 98_765
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 904) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }

        // Populate secondary-display thumbnail cache & deferred unacted voice fragment pre-lock.
        session.thumbnailSource.storeThumbnail(frame.cgImage, for: secondaryDisplayID)
        XCTAssertFalse(session.thumbnailSource.cachedThumbnails(for: [secondaryDisplayID]).isEmpty)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_buf1")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_buf1")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_buf2")
        session.dispatchEventForTesting(
            .userTranscript("pre-lock deferred clause", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_buf1"),
            telemetryUtteranceID: "u_buf1"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.count, 1)

        // Lock clears both secondary-display thumbnail cache AND unactedVoiceBuffer.
        session.handleScreenLockStateChanged(locked: true)
        XCTAssertTrue(
            session.thumbnailSource.cachedThumbnails(for: [secondaryDisplayID]).isEmpty,
            "Screen lock must invalidate secondary-display thumbnail cache"
        )
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Screen lock must clear unactedVoiceBuffer")

        // Unlock also invalidates any thumbnail cached before unlock settles.
        session.thumbnailSource.storeThumbnail(frame.cgImage, for: secondaryDisplayID)
        session.handleScreenLockStateChanged(locked: false)
        XCTAssertTrue(
            session.thumbnailSource.cachedThumbnails(for: [secondaryDisplayID]).isEmpty,
            "Screen unlock must also invalidate secondary-display thumbnail cache"
        )
    }

    @MainActor
    func testSuspendedPreLockOnsetCaptureCompletingAfterUnlockDoesNotOverwriteFreshLatestFrame() async throws {
        _ = NSApplication.shared
        let preLockFrame = makeTaggedFrame(tagByte: 0x11)
        let postUnlockFrame = makeTaggedFrame(tagByte: 0xEE)
        let isLocked = SharedLockedBox(false)
        let callIndex = SharedLockedBox(0)
        let firstCaptureEntered = expectation(description: "Pre-lock onset capture suspended")
        let firstCaptureContinuation = SharedLockedBox<CheckedContinuation<CapturedFrame?, Never>?>(nil)

        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    var idx = 0
                    callIndex.mutate { $0 += 1; idx = $0 }
                    if idx == 1 {
                        return await withCheckedContinuation { cont in
                            firstCaptureContinuation.value = cont
                            firstCaptureEntered.fulfill()
                        }
                    }
                    return postUnlockFrame
                },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 905) },
                postActionSleep: { _ in }
            )
        )
        defer {
            firstCaptureContinuation.value?.resume(returning: nil)
            firstCaptureContinuation.value = nil
            session.interrupt(playCue: false)
        }
        session.screenLockStateProviderForTesting = { isLocked.value }

        // 1. Pre-lock speech onset starts capture #1 and suspends mid-capture.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prelock_race")
        await fulfillment(of: [firstCaptureEntered], timeout: 2.0)

        // 2. Screen locks and unlocks (bumping frameInvalidationGeneration), then fresh capture #2 publishes postUnlockFrame!
        isLocked.value = true
        session.handleScreenLockStateChanged(locked: true)
        isLocked.value = false
        session.handleScreenLockStateChanged(locked: false)

        let freshCaptured = await session.captureLatestFrameForTesting(forceFresh: true)
        XCTAssertEqual(freshCaptured?.jpegData, postUnlockFrame.jpegData)
        XCTAssertEqual(session.latestFrame?.jpegData, postUnlockFrame.jpegData)

        // 3. Now resume suspended pre-lock capture #1 returning stale preLockFrame -> MUST NOT overwrite latestFrame!
        firstCaptureContinuation.value?.resume(returning: preLockFrame)
        firstCaptureContinuation.value = nil
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(
            session.latestFrame?.jpegData,
            postUnlockFrame.jpegData,
            "Suspended pre-lock onset capture completing after unlock must NEVER overwrite fresh post-unlock latestFrame"
        )
        XCTAssertNil(session.prewarmedFrame)
        XCTAssertNil(session.speechOnsetSnapshot)
    }

    @MainActor
    func testIsScreenLockedNowSelfHealsWhenLiveCGSessionReportsUnlockedAfterMissedUnlockNotification() async throws {
        _ = NSApplication.shared
        let liveLocked = SharedLockedBox(true)
        let freshFrame = makeTaggedFrame(tagByte: 0xDD)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in freshFrame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 906) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.liveScreenLockProbeForTesting = { liveLocked.value }

        // Lock notification latches isScreenLockedByNotification = true while live CGSession is locked.
        session.handleScreenLockStateChanged(locked: true)
        XCTAssertTrue(session.isScreenLockedNow())

        // Simulate sleep/wake dropping `com.apple.screenIsUnlocked`: live CGSession now reports unlocked,
        // WITHOUT any unlock notification being delivered!
        liveLocked.value = false
        XCTAssertFalse(
            session.isScreenLockedNow(),
            "isScreenLockedNow() must self-heal when authoritative live CGSession reports unlocked"
        )

        // Voice turn proceeds cleanly after self-heal with a fresh capture.
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_self_healed"
        )
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent, "Voice turn must succeed cleanly after missed-unlock self-heal")
        let jpeg = await transport.sentTurns[0].attachedJPEGs.first
        XCTAssertEqual(jpeg, freshFrame.jpegData)
    }

    // MARK: - Issue #73: Clear stale speechOnsetSnapshot on consumption, barge-in & OS focus change

    @MainActor
    func testSpeechOnsetSnapshotClearedOnConsumptionRefreshedOnBargeInAndInvalidatedOnExternalOSAction() async throws {
        _ = NSApplication.shared
        let transport = HardeningSpeculativeTransport()
        let frame = makeTaggedFrame(tagByte: 0x33)
        let activeApp = SharedLockedBox(AppIdentity(name: "GitHub Copilot", bundleID: "com.github.copilot", pid: 1001))
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            ]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { activeApp.value },
                postActionSleep: { _ in },
                symbolicShortcut: { name in (true, "Triggered \(name)") }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.frontmostWindowIDProviderForTesting = { pid in CGWindowID(pid * 10) }
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }

        // Part A: Consume-once on submitPrompt.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u1")
        let onsetCaptured = await waitUntil { session.speechOnsetSnapshot?.onsetAppName == "GitHub Copilot" }
        XCTAssertTrue(onsetCaptured)

        session.dispatchEventForTesting(
            .userTranscript("Switch window", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u1"
        )
        let sent1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent1)
        XCTAssertNil(session.speechOnsetSnapshot, "submitPrompt must consume and clear speechOnsetSnapshot immediately")

        // Part B: Active-turn barge-in speech_started refreshes speechOnsetSnapshot to live app WITHOUT spawning speechOnsetTask.
        activeApp.value = AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 2002)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u2")
        XCTAssertNil(session.speechOnsetTask, "Active-turn barge-in must not spawn a wasted prewarm capture task")
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetAppName, "Microsoft Teams")
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetAppPID, 2002)
        XCTAssertNil(session.speechOnsetSnapshot?.prewarmedFrame)

        // Barge-in merges into Turn 2 (since Turn 1 is still unacted) -> Turn 2 MUST use Microsoft Teams, NEVER GitHub Copilot!
        session.dispatchEventForTesting(
            .userTranscript("Check calendar", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u2"
        )
        let sent2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(sent2)
        XCTAssertEqual(session.turnDefaultTargetApp?.name, "Microsoft Teams")
        XCTAssertNil(session.speechOnsetSnapshot, "Turn 2 consumption must clear speechOnsetSnapshot")
        let turn2Text = await transport.sentTurns[1].text
        XCTAssertTrue(turn2Text.contains("Focused UI:\nMicrosoft Teams"), "Tier-2 Focused UI must reflect refreshed barge-in app:\n\(turn2Text)")
        XCTAssertFalse(turn2Text.contains("GitHub Copilot"), "Stale Turn 1 app must never leak into Turn 2:\n\(turn2Text)")

        // Finish Turn 2 cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let idle = await waitUntil { session.state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(idle)

        // Part C: External OS action (`hotkey show_desktop`) invalidates speechOnsetSnapshot completely (including onsetAppName/PID).
        activeApp.value = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 3003)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u3")
        let chromeOnset = await waitUntil { session.speechOnsetSnapshot?.onsetAppPID == 3003 }
        XCTAssertTrue(chromeOnset)

        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, rawLine: "hotkey show_desktop", hotkeyName: "show_desktop")
        )
        XCTAssertNil(
            session.speechOnsetSnapshot,
            "External OS action invalidation must clear speechOnsetSnapshot (including stale onsetAppPID/onsetAppName)"
        )

        activeApp.value = AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 4004)
        session.dispatchEventForTesting(
            .userTranscript("Show desktop files", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u3"
        )
        let sent3 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(sent3)
        XCTAssertEqual(session.turnDefaultTargetApp?.name, "Finder")
        let turn3Text = await transport.sentTurns[2].text
        XCTAssertTrue(turn3Text.contains("Focused UI:\nFinder"), turn3Text)
        XCTAssertFalse(turn3Text.contains("Google Chrome"), "Invalidated Chrome onset must not leak after show_desktop:\n\(turn3Text)")

        // Finish Turn 3 cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("stop\n"))
        session.dispatchEventForTesting(.responseDone)
        let idle2 = await waitUntil { session.state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(idle2)

        // Part D: Consume-once on adoptPromotedSpeculativeTurn.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec")
        let specOnset = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame != nil }
        XCTAssertTrue(specOnset)
        session.dispatchEventForTesting(
            .stablePartialTranscript("Inspect desktop", utteranceMetrics: nearFieldMetrics(), itemID: "item_spec"),
            telemetryUtteranceID: "u_spec"
        )
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec")
        let specStarted = await waitUntil { await transport.speculativeStarts.count == 1 }
        XCTAssertTrue(specStarted)

        session.dispatchEventForTesting(
            .userTranscript("Inspect desktop", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "item_spec"),
            telemetryUtteranceID: "u_spec"
        )
        let promoted = await waitUntil { session.speechOnsetSnapshot == nil && session.state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(promoted, "adoptPromotedSpeculativeTurn must consume and clear speechOnsetSnapshot")
    }

    // MARK: - Issue #76: Per-turn MemoryConsolidator fallback_retry_pattern (no cross-turn / hotkey false positives)

    func testMemoryConsolidationFallbackRetryIsStrictlyPerTurnAndIgnoresRoutineHotkeys() {
        // 1. Exact cross-turn false positive from Issue #76:
        //    Turn 1 sends a chat message, Turn 3 opens Spotlight -> Chrome -> Enter. Zero failures!
        let turn1 = MemoryTrajectoryRecord(
            userPrompt: "发一条晚上好",
            frontmostApps: ["ChatApp"],
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text 晚上好", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
            ]
        )
        let turn3 = MemoryTrajectoryRecord(
            userPrompt: "打开浏览器",
            frontmostApps: ["Browser"],
            executedCommands: [
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey spotlight", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Browser", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
            ]
        )
        XCTAssertFalse(
            MemoryConsolidationTrigger.matchesFallbackRetryPattern([turn1, turn3]),
            "Cross-turn text + hotkey spotlight + text must NEVER false-trigger fallback_retry_pattern"
        )
        XCTAssertNil(MemoryConsolidationTrigger.evaluate(records: [turn1, turn3], isSessionEnding: false))

        // 2. Even within the SAME turn, a routine successful `hotkey spotlight` between two texts is navigation, not retry.
        let sameTurnNavigation = MemoryTrajectoryRecord(
            userPrompt: "记录并打开日历",
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text draft note", ok: true),
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey spotlight", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Calendar", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
            ]
        )
        XCTAssertFalse(
            MemoryConsolidationTrigger.matchesFallbackRetryPattern([sameTurnNavigation]),
            "Ordinary successful hotkey must not be classified as an input retry"
        )

        // 3. Cross-turn failure (Turn 1 failed with no recovery; Turn 2 succeeded independently) must NOT trigger.
        let failedTurn = MemoryTrajectoryRecord(
            userPrompt: "点一下",
            executedCommands: [
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: false, error: "blocked"),
            ]
        )
        let laterSuccessTurn = MemoryTrajectoryRecord(
            userPrompt: "下一个任务",
            executedCommands: [
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
            ]
        )
        XCTAssertFalse(MemoryConsolidationTrigger.matchesFallbackRetryPattern([failedTurn, laterSuccessTurn]))

        // 3b. Within-turn normal successful submit (`press enter`) or `click` resets prior text tracking
        //     so two unrelated text edits in the same turn never false-trigger `.fallbackRetryPattern`.
        let twoUnrelatedEdits = MemoryTrajectoryRecord(
            userPrompt: "填标题和正文",
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text Alice", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press cmd+a", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Hello there", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
            ]
        )
        XCTAssertFalse(
            MemoryConsolidationTrigger.matchesFallbackRetryPattern([twoUnrelatedEdits]),
            "Successful click between two unrelated text inputs in the same turn must reset retry state"
        )
        let twoSubmittedFields = MemoryTrajectoryRecord(
            userPrompt: "提交两个字段",
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text Title", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press backspace", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Body", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
            ]
        )
        XCTAssertFalse(
            MemoryConsolidationTrigger.matchesFallbackRetryPattern([twoSubmittedFields]),
            "Successful submit press between two unrelated text edits in the same turn must reset retry state"
        )

        // 4. Genuine within-turn clear/retarget retry STILL triggers `.fallbackRetryPattern`.
        let realRetry = MemoryTrajectoryRecord(
            userPrompt: "找联系人",
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text 牛争", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press cmd+a", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Zheng Niu", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
            ]
        )
        XCTAssertEqual(MemoryConsolidationTrigger.evaluate(records: [realRetry]), .fallbackRetryPattern)

        // 5. Genuine within-turn failure + substantive recovery STILL triggers `.fallbackRetryPattern`.
        let realErrorRecovery = MemoryTrajectoryRecord(
            userPrompt: "打开搜索",
            executedCommands: [
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey unknown", ok: false, error: "invalid"),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
            ]
        )
        XCTAssertEqual(MemoryConsolidationTrigger.evaluate(records: [realErrorRecovery]), .fallbackRetryPattern)
    }

    // MARK: - Round-2 Delta Negative Controls

    @MainActor
    func testEarlyPlannerContinuationUIDResolvedOnInterruptCannotResubmit() async throws {
        _ = NSApplication.shared
        let frame = makeTaggedFrame(tagByte: 0x61)
        let transport = HardeningSpeculativeTransport()
        let mono = HardeningClock(start: 500.0)
        let state = AppState()
        state.isVoiceActive = true

        let cfg = EnvConfig(values: [
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_JEV_MODE": "off",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_MIN_ELAPSED_MS": "0",
            "SKYDIVE_DECISION_ENDPOINT": "https://unit-test.services.ai.azure.com",
            "SKYDIVE_DECISION_API_KEY": "test-key",
        ])
        let sidecar = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [HardeningDecisionDispatchProtocol.self],
            monotonicNowProvider: { mono.now }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 951) },
                postActionSleep: { _ in }
            ),
            cloudDecisionSidecar: sidecar
        )
        defer { session.interrupt(playCue: false) }
        session.monotonicNowProvider = { mono.now }

        // Trigger a real Early-Planner turn on u_early_1.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_1")
        mono.advance(seconds: 1.5)
        session.dispatchEventForTesting(
            .userTranscript("查一下明天的天气然后发给我", isFinal: false, utteranceMetrics: nearFieldMetrics(), itemID: "it_e1"),
            telemetryUtteranceID: "u_early_1"
        )
        let earlyDispatched = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(earlyDispatched, "Cloud Decision should dispatch an early planner turn")

        // User continues the same early chain with u_early_2 (takes `continuingActiveEarlyTurnChain` branch),
        // then hits Double-Escape (`interrupt(playCue: false)`).
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_early_1")
        mono.advance(seconds: 0.2)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_2")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_early_2")
        session.interrupt(playCue: false)

        // Delayed Final for u_early_2 arrives AFTER interrupt -> MUST be dropped and never resubmit!
        session.dispatchEventForTesting(
            .userTranscript("顺便记到日历", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_e2"),
            telemetryUtteranceID: "u_early_2"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        var sentCount = await transport.sentTurns.count
        XCTAssertEqual(sentCount, 1, "Interrupted Early-Planner continuation UID must be resolved and never resubmit")

        // Also verify interrupting the INITIAL early-planner UID *before* its first `speechStopped`!
        mono.advance(seconds: 3.0)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_init")
        mono.advance(seconds: 1.5)
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录记一下明天安排", isFinal: false, utteranceMetrics: nearFieldMetrics(), itemID: "it_ei"),
            telemetryUtteranceID: "u_early_init"
        )
        let secondEarlyDispatched = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(secondEarlyDispatched)

        // Double-Escape BEFORE `speechStopped` ever fires on `u_early_init`.
        session.interrupt(playCue: false)
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录记一下明天安排", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_ei"),
            telemetryUtteranceID: "u_early_init"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        sentCount = await transport.sentTurns.count
        XCTAssertEqual(sentCount, 2, "Initial early-planner UID interrupted before speechStopped must be resolved")
    }

    @MainActor
    func testScreenLockQuarantinesPreemptedOlderUtteranceAndClearsPendingPartialBrakes() async throws {
        _ = NSApplication.shared
        let frame = makeTaggedFrame(tagByte: 0x62)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 952) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }

        // Subcase A: Pre-lock uA stops and is preempted by uB (uA sits in preempted tracking awaiting Final).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "uA_preempt")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "uA_preempt")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "uB_preempt")

        session.handleScreenLockStateChanged(locked: true)
        session.handleScreenLockStateChanged(locked: false)

        // Delayed Final for preempted uA arrives AFTER unlock -> MUST be dropped!
        session.dispatchEventForTesting(
            .userTranscript("发消息给所有人", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_A_preempt"),
            telemetryUtteranceID: "uA_preempt"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        let afterPreemptedCount = await transport.sentTurns.count
        XCTAssertEqual(afterPreemptedCount, 0, "Pre-lock preempted A Final must be quarantined and dropped after unlock")

        // Subcase B: Pending partial brake (`u_pb` -> "不要") while idle is ALSO cleared & resolved on lock.
        session.submitTextPrompt("Draft task")
        let seededTurn = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(seededTurn)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(
            .userTranscript("不要", isFinal: false, utteranceMetrics: nearFieldMetrics(peak: 0.025), itemID: "it_pb"),
            telemetryUtteranceID: "u_pb"
        )

        session.handleScreenLockStateChanged(locked: true)
        session.handleScreenLockStateChanged(locked: false)

        session.dispatchEventForTesting(
            .userTranscript("不要太快", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_pb"),
            telemetryUtteranceID: "u_pb"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        let sentCount = await transport.sentTurns.count
        XCTAssertEqual(sentCount, 1, "Pending partial-brake rewrite must be cleared/resolved on lock and blocked after unlock")
    }

    @MainActor
    func testFirstPostUnlockTextTurnSucceedsAfterMissedUnlockNotification() async throws {
        _ = NSApplication.shared
        let liveLocked = SharedLockedBox(true)
        let freshFrame = makeTaggedFrame(tagByte: 0x63)
        let transport = HardeningSpeculativeTransport()
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in freshFrame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 953) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.liveScreenLockProbeForTesting = { liveLocked.value }

        // Lock notification latches true, then macOS unlocks while dropping the unlock notification.
        session.handleScreenLockStateChanged(locked: true)
        liveLocked.value = false

        // First post-unlock action is a TEXT turn (never called isScreenLockedNow() beforehand!).
        session.submitTextPrompt("Check status")
        let sent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(sent, "First post-unlock text turn must self-heal before snapshotting generation and never hang")
        let attached = await transport.sentTurns[0].attachedJPEGs.first
        XCTAssertEqual(attached, freshFrame.jpegData)
    }

    @MainActor
    func testFastUserSwitchingConsoleResignAndPTTPartialAdmissionGuards() async throws {
        _ = NSApplication.shared
        let frame = makeTaggedFrame(tagByte: 0x64)
        let transport = HardeningSpeculativeTransport()
        let clock = HardeningClock(start: 4_000.0)
        let state = AppState()
        state.isVoiceActive = true

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 954) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        session.monotonicNowProvider = { clock.now }
        // Simulate Fast User Switching: CGSSessionScreenIsLocked is absent (`false`), yet console session resigned active.
        session.liveScreenLockProbeForTesting = { false }

        session.handleConsoleSessionActiveChanged(active: false)
        XCTAssertTrue(
            session.isScreenLockedNow(),
            "Console resign-active (Fast User Switching) must NOT be cleared by CGSSessionScreenIsLocked == false"
        )
        session.dispatchEventForTesting(
            .userTranscript("打开备忘录", isFinal: true, utteranceMetrics: nearFieldMetrics()),
            telemetryUtteranceID: "u_fsu"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        let blockedCount = await transport.sentTurns.count
        XCTAssertEqual(blockedCount, 0)

        session.handleConsoleSessionActiveChanged(active: true)
        XCTAssertFalse(session.isScreenLockedNow(), "Console become-active must clear isConsoleSessionInactive")

        // Part B (PTT partial activity & partial-brake rewrite admission guard):
        state.voiceInteractionMode = .pushToTalk
        session.setPushToTalkActive(true)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_ptt_1")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_ptt_1")
        session.setPushToTalkActive(false)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_noptt_2")
        session.dispatchEventForTesting(
            .userTranscript("admitted ptt clause", isFinal: true, utteranceMetrics: nearFieldMetrics(), itemID: "it_ptt_1"),
            telemetryUtteranceID: "u_ptt_1"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt, 4_000.0)

        // Non-PTT partial at +6s MUST NOT extend unactedVoiceBuffer.lastActivityAt!
        clock.advance(seconds: 6.0)
        session.dispatchEventForTesting(
            .stablePartialTranscript("bystander talking", utteranceMetrics: nearFieldMetrics(), itemID: "it_noptt_2"),
            telemetryUtteranceID: "u_noptt_2"
        )
        XCTAssertEqual(
            session.unactedVoiceBuffer.lastActivityAt,
            4_000.0,
            "Non-PTT partial in PTT mode must not extend unactedVoiceBuffer inactivity anchor"
        )

        // Non-PTT partial brake ("别发") growing into rewrite ("别发，打开 Chrome") MUST NOT submit in PTT mode!
        session.submitTextPrompt("Active turn")
        let activeTurnSent = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(activeTurnSent)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_noptt_brake")
        session.dispatchEventForTesting(
            .userTranscript("别发", isFinal: false, utteranceMetrics: nearFieldMetrics(peak: 0.025), itemID: "it_npb"),
            telemetryUtteranceID: "u_noptt_brake"
        )
        session.dispatchEventForTesting(
            .userTranscript("别发，打开 Chrome", isFinal: true, utteranceMetrics: nearFieldMetrics(peak: 0.06), itemID: "it_npb"),
            telemetryUtteranceID: "u_noptt_brake"
        )
        try? await Task.sleep(nanoseconds: 60_000_000)
        let afterNonPTTRewrite = await transport.sentTurns.count
        XCTAssertEqual(afterNonPTTRewrite, 1, "Non-PTT rewritten partial-brake Final must not submit in PTT mode")

        // ItemID-only (nil UID) partial-brake rewrite MUST fail closed in PTT mode even if a newer PTT utterance started!
        session.submitTextPrompt("Active turn 2")
        let activeTurn2Sent = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(activeTurn2Sent)
        session.dispatchEventForTesting(.responseCreated)
        session.setPushToTalkActive(false)
        session.dispatchEventForTesting(
            .userTranscript("不要", isFinal: false, utteranceMetrics: nearFieldMetrics(peak: 0.025), itemID: "it_nil_uid_pb"),
            telemetryUtteranceID: nil
        )
        // Newer genuine PTT utterance starts so `activeVoiceTelemetryUtteranceID` has PTT=true.
        session.setPushToTalkActive(true)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_newer_ptt")
        // Late nil-UID rewritten Final for `it_nil_uid_pb` MUST NOT inherit `u_newer_ptt`'s PTT=true!
        session.dispatchEventForTesting(
            .userTranscript("不要太快", isFinal: true, utteranceMetrics: nearFieldMetrics(peak: 0.06), itemID: "it_nil_uid_pb"),
            telemetryUtteranceID: nil
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        let afterNilUIDRewrite = await transport.sentTurns.count
        XCTAssertEqual(afterNilUIDRewrite, 2, "Nil-UID partial-brake rewrite must fail closed in PTT mode without borrowing newer PTT UID")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
    }
}
