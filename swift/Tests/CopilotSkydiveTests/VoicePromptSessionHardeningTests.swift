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

    // MARK: - Issue #145: Direct-Action First prompt + Spotlight Enter exemption under opt-in voiceHold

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
                prompt.contains("already active or clearly visible on screen, interact with it directly in the fewest steps"),
                "Expected universal shortest-visible-path guidance in \(format.rawValue) prompt"
            )
            XCTAssertFalse(
                prompt.contains("Never click the Dock unless asked"),
                "Rigid Dock ban must be removed from \(format.rawValue) prompt"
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
    func testOptInVoiceHoldExemptsSpotlightEnterThroughRealCommandExecutorWhileBlockingAppEnter() async throws {
        _ = NSApplication.shared
        let transport = SharedMockRealtimeTransport()
        let frame = makeTaggedFrame(tagByte: 55)
        let state = AppState()
        state.isVoiceActive = true

        // Opt INTO voiceHold (`SKYDIVE_VOICE_HOLD_ENABLED=1`) and use real CommandExecutor + VirtualInput.performOffMain!
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": "0",
                "SKYDIVE_VOICE_HOLD_ENABLED": "1",
            ]),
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

        let executedTools = SharedLockedBox<[String]>([])
        session.onToolExecuted = { record in
            if record.ok { executedTools.mutate { $0.append(record.name) } }
        }

        // Start Turn 1, then arm opt-in voiceHold via ongoing user speech (`u_mid`).
        session.dispatchEventForTesting(.userTranscript("Launch app", isFinal: true), telemetryUtteranceID: "u_init")
        let started = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.responseCreated)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mid")
        XCTAssertTrue(session.executionPermit.isHeld, "Opt-in voiceHold must arm ExecutionPermit")
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 1)

        // 1. Agent-opened Spotlight sequence (`hotkey spotlight -> text App -> press enter`) MUST NOT freeze
        //    even while `executionPermit.isHeld == true` AND executing through real `VirtualInput.postKey`!
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Calendar\npress enter\n"))
        let spotlightDone = await waitUntil {
            session.effectLedger.confirmedExecutedDescriptions.contains("press enter")
        }
        XCTAssertTrue(
            spotlightDone,
            "Spotlight launch press enter must bypass opt-in voiceHold even through real CommandExecutor/VirtualInput; confirmed=\(session.effectLedger.confirmedExecutedDescriptions)"
        )
        XCTAssertTrue(session.executionPermit.isHeld, "Ongoing speech hold must remain active for subsequent non-Spotlight commits")

        // 2. Subsequent regular app `press enter` (after Spotlight exited) MUST still park under opt-in voiceHold!
        let countBeforeAppEnter = executedTools.value.count
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        let parkedOnAppEnter = await waitUntil { session.replyState.executingCommandKind == .press }
        XCTAssertTrue(parkedOnAppEnter)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(
            executedTools.value.count,
            countBeforeAppEnter,
            "Non-Spotlight press enter must remain blocked while opt-in voiceHold is active"
        )
    }

    // MARK: - Issue #105: 30s TTL, activity-anchored continuous speech, eager speculation pruning & privacy-safe telemetry

    func testUnactedVoiceFragmentBuffer30sDefaultAndContinuousMonologueRetention() {
        XCTAssertEqual(UnactedVoiceFragmentBuffer.defaultMaxWindowSeconds, 30.0)

        // 1. Default 30s window preserves a 15s pause (which the old 10s TTL silently dropped).
        var defaultBuf = UnactedVoiceFragmentBuffer()
        XCTAssertNil(defaultBuf.record(fragment: "clause one", at: 100.0, now: 100.0, telemetryUtteranceID: "u01"))
        let composedAt15s = defaultBuf.composePrompt(latestVoice: "clause two", now: 115.0)
        XCTAssertEqual(composedAt15s.coalescedCount, 1)
        XCTAssertTrue(composedAt15s.prompt.contains("clause one"))

        // Idle gap > 30s evicts and returns privacy-safe eviction report.
        let eviction = defaultBuf.pruneExpired(now: 131.0)
        XCTAssertEqual(eviction?.evictedCount, 1)
        XCTAssertEqual(eviction?.reason, "ttl_expired")
        XCTAssertGreaterThanOrEqual(eviction?.oldestAgeMs ?? 0, 31_000.0)
        XCTAssertTrue(defaultBuf.isEmpty)

        // 2. Activity-anchored expiry retains a 14s continuous monologue even with a 10s inactivity window.
        var continuousBuf = UnactedVoiceFragmentBuffer(maxFragments: 4, maxWindowSeconds: 10.0)
        XCTAssertNil(continuousBuf.record(fragment: "part A", at: 200.0, now: 200.0, telemetryUtteranceID: "uA"))
        XCTAssertNil(continuousBuf.record(fragment: "part B", at: 206.0, now: 206.0, telemetryUtteranceID: "uB"))
        XCTAssertNil(continuousBuf.record(fragment: "part C", at: 212.0, now: 212.0, telemetryUtteranceID: "uC"))
        XCTAssertTrue(continuousBuf.hasActiveEntries(at: 214.0))
        let composed = continuousBuf.composePrompt(latestVoice: "part D", now: 214.0)
        XCTAssertEqual(composed.coalescedCount, 3, "Continuous monologue must not drop 14s-old part A")
        XCTAssertTrue(composed.prompt.contains("part A | part B | part C"))
    }

    @MainActor
    func testExpiredUnactedFragmentsEagerlyPrunedBeforeSpeculationWithPrivacySafeEvictionTelemetry() async throws {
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
        session.nowProvider = { clock.now }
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

        // Advance past 30s TTL without clearing buffer manually, then stop u_next with a partial.
        clock.advance(seconds: 31.5)
        session.dispatchEventForTesting(
            .stablePartialTranscript("Open calendar", utteranceMetrics: nearFieldMetrics(), itemID: "item_next"),
            telemetryUtteranceID: "u_next"
        )
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_next")

        // Expired entry MUST be eagerly pruned so speculation is NOT skipped!
        let specLaunched = await waitUntil { await transport.speculativeStarts.count == 1 }
        XCTAssertTrue(specLaunched, "Expired unactedVoiceBuffer entry must be pruned before speculation gating")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)

        logger.flush()
        let records = try readJSONLRecords(from: eventsURL)
        let evictions = records.filter { ($0["name"] as? String) == "voice.unacted_fragment_evicted" }
        XCTAssertEqual(evictions.count, 1, "Must emit voice.unacted_fragment_evicted telemetry")
        let evt = try XCTUnwrap(evictions.first)
        XCTAssertEqual(evt["evicted_count"] as? Int, 1)
        let oldestAgeMs = (evt["oldest_age_ms"] as? Double) ?? Double(evt["oldest_age_ms"] as? Int ?? 0)
        XCTAssertGreaterThanOrEqual(oldestAgeMs, 31_000.0)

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
}
