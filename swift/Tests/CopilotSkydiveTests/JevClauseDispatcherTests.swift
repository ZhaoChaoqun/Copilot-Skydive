import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles

private final class JevFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 1000.0) {
        self.current = start
    }

    var now: TimeInterval {
        lock.withLock { current }
    }

    func advance(ms: Double) {
        lock.withLock { current += ms / 1000.0 }
    }
}

private final class JevLaunchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var launches: [LocalPrepAppTarget] = []

    func record(_ target: LocalPrepAppTarget) {
        lock.withLock { launches.append(target) }
    }

    var targets: [LocalPrepAppTarget] {
        lock.withLock { launches }
    }

    var count: Int {
        lock.withLock { launches.count }
    }
}

private actor JevControlledStreamHandle {
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var terminated = false

    func attach(_ cont: AsyncThrowingStream<Data, Error>.Continuation) {
        continuation = cont
    }

    func yieldSSE(_ payload: String) {
        continuation?.yield(Data(payload.utf8))
    }

    func finish() {
        continuation?.finish()
        continuation = nil
    }

    func markTerminated() {
        terminated = true
    }

    var isTerminated: Bool { terminated }
}

private actor JevResponsesStreamRecorder {
    struct Entry {
        let bodyData: Data
        let handle: JevControlledStreamHandle
    }

    private var entries: [Entry] = []

    func record(request: URLRequest, handle: JevControlledStreamHandle) {
        entries.append(Entry(bodyData: request.httpBody ?? Data(), handle: handle))
    }

    func requestCount() -> Int { entries.count }

    func handle(at index: Int) -> JevControlledStreamHandle? {
        guard index >= 0 && index < entries.count else { return nil }
        return entries[index].handle
    }

    func decodedBody(at index: Int) throws -> [String: Any] {
        guard index >= 0 && index < entries.count else { return [:] }
        return (try JSONSerialization.jsonObject(with: entries[index].bodyData) as? [String: Any]) ?? [:]
    }

    func rawBodyText(at index: Int) -> String {
        guard index >= 0 && index < entries.count else { return "" }
        return String(decoding: entries[index].bodyData, as: UTF8.self)
    }
}

private struct JevSlowMockScorer: JevSemanticScorer {
    let delayMs: UInt64
    let result: JevDecision?

    func disambiguate(_ context: JevSLMContext) async -> JevDecision? {
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        return result
    }
}

private final class JevStubSpeechDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "jev_stub_silero"
    private let lock = NSLock()
    private var probs: [Float]

    init(probs: [Float]) {
        self.probs = probs
    }

    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.withLock {
            let p = probs.isEmpty ? Float(0.0) : probs.removeFirst()
            let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
            return SpeechActivityEvaluation(probability: p, isSpeech: p >= threshold, inferenceMs: 0.1, detectorName: name)
        }
    }

    func reset() {}
}

// MARK: - JevClauseDispatcherTests

final class JevClauseDispatcherTests: XCTestCase {

    // MARK: - Shared Fixtures

    private static func makeInstalledCatalog() -> LocalInstalledAppCatalog {
        LocalInstalledAppCatalog(installedApps: [
            InstalledAppRecord(
                canonicalName: "Microsoft Teams",
                bundleID: "com.microsoft.teams2",
                appURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app")
            ),
            InstalledAppRecord(
                canonicalName: "Google Chrome",
                bundleID: "com.google.Chrome",
                appURL: URL(fileURLWithPath: "/Applications/Google Chrome.app")
            ),
            InstalledAppRecord(
                canonicalName: "Safari",
                bundleID: "com.apple.Safari",
                appURL: URL(fileURLWithPath: "/Applications/Safari.app")
            ),
            InstalledAppRecord(
                canonicalName: "Mail",
                bundleID: "com.apple.mail",
                appURL: URL(fileURLWithPath: "/System/Applications/Mail.app")
            ),
            InstalledAppRecord(
                canonicalName: "Notes",
                bundleID: "com.apple.Notes",
                appURL: URL(fileURLWithPath: "/System/Applications/Notes.app")
            ),
            InstalledAppRecord(
                canonicalName: "Calendar",
                bundleID: "com.apple.iCal",
                appURL: URL(fileURLWithPath: "/System/Applications/Calendar.app")
            ),
            InstalledAppRecord(
                canonicalName: "WeChat",
                bundleID: "com.tencent.xinWeChat",
                appURL: URL(fileURLWithPath: "/Applications/WeChat.app")
            ),
            InstalledAppRecord(
                canonicalName: "Visual Studio Code",
                bundleID: "com.microsoft.VSCode",
                appURL: URL(fileURLWithPath: "/Applications/Visual Studio Code.app")
            ),
        ])
    }

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.jev.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSolidFrame(displayID: CGDirectDisplayID = 701) throws -> CapturedFrame {
        let width = 1280
        let height = 720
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
        ctx.setFillColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 32, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeTelemetryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-jev-telemetry-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        var records: [[String: Any]] = []
        for line in content.split(separator: "\n") where !line.isEmpty {
            if let data = line.data(using: .utf8),
               let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                records.append(obj)
            }
        }
        return records
    }

    private func sseCompletedPayload(responseID: String, deltas: [String]) -> String {
        var out = "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}\n\n"
        for d in deltas {
            let escaped = d
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            out += "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(escaped)\"}\n\n"
        }
        out += "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":12}}}\n\n"
        return out
    }

    private func makeSinePCM16(durationMs: Int, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 300.0 * Double(i) / Double(sampleRate)
            let sample = Int16(clamping: Int((peakAmplitude * sin(phase) * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeTestEnvConfig(extra: [String: String] = [:]) -> EnvConfig {
        var values: [String: String] = [
            "AZURE_OPENAI_ENDPOINT": "https://example.openai.azure.com/",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_TELEMETRY": "1",
            "SKYDIVE_TELEMETRY_SCREENSHOTS": "0",
            "SKYDIVE_JEV_MODE": "active",
            "SKYDIVE_JEV_PREP_ENABLED": "1",
            "SKYDIVE_JEV_SLM_ENABLED": "0",
        ]
        for (k, v) in extra { values[k] = v }
        return EnvConfig(values: values)
    }

    // MARK: - 1. EnvConfig Mode Parsing & Defaults

    func testEnvConfigJevModeAndFeatureFlagDefaults() {
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.jevMode, .active, "SKYDIVE_JEV_MODE must default to active")
        XCTAssertTrue(defaults.jevPrepEnabled, "SKYDIVE_JEV_PREP_ENABLED must default to true")
        XCTAssertFalse(defaults.jevSLMEnabled, "SKYDIVE_JEV_SLM_ENABLED must default to false to avoid cold SLM latency")

        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_JEV_MODE": "off"]).jevMode, .off)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_JEV_MODE": "shadow"]).jevMode, .shadow)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_JEV_MODE": "active"]).jevMode, .active)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_JEV_PREP_ENABLED": "0"]).jevPrepEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_JEV_SLM_ENABLED": "1"]).jevSLMEnabled)
    }

    // MARK: - 2. Short Single-Clause Passthrough (Never Triggers Prep)

    func testShortSingleClauseNeverTriggersPrepEvenAcrossMultipleFrames() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        for (idx, phrase) in ["打开 Chrome", "打开 Teams", "打开 Chrome 吧", "Open Chrome", "Open Teams please"].enumerated() {
            let uid = "short-\(idx)"
            let d1 = dispatcher.evaluatePartial(.init(utteranceID: uid, text: phrase, timestampMonotonic: 100.0))
            let d2 = dispatcher.evaluatePartial(.init(utteranceID: uid, text: phrase, timestampMonotonic: 100.4))
            XCTAssertEqual(d1, .dispatchFull, "Short single-clause '\(phrase)' frame 1 must passthrough as .dispatchFull")
            XCTAssertEqual(d2, .dispatchFull, "Short single-clause '\(phrase)' frame 2 must STILL passthrough without Prep")
        }
    }

    // MARK: - 3. Continuous Compound CN & EN Utterances (Guardrail #1 Stability + Boundary + Verified App)

    func testCompoundChineseAndEnglishUtterancesRequireTwoFramesAnd250msAndBoundaryBeforeDispatchPrep() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        // Chinese compound utterance:
        // Frame 1 (t=10.00): connector present, only 1 frame -> .hold
        let cn1 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_cn",
            text: "打开 Teams 然后",
            timestampMonotonic: 10.00
        ))
        XCTAssertEqual(cn1, .hold(reason: "awaiting_clause_stability"))

        // Frame 2 (t=10.15, 150ms < 250ms): 2 frames, span too short -> .hold
        let cn2 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_cn",
            text: "打开 Teams 然后给 Yulin",
            timestampMonotonic: 10.15
        ))
        XCTAssertEqual(cn2, .hold(reason: "awaiting_clause_stability_window"))

        // Frame 3 (t=10.30, 300ms >= 250ms): 3 frames >= 2, span >= 250ms, connector + verified app -> .dispatchPrep!
        let cn3 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_cn",
            text: "打开 Teams 然后给 Yulin 发条消息说晚上一起吃饭吧",
            timestampMonotonic: 10.30
        ))
        guard case .dispatchPrep(let cnTarget, let cnClause, let cnConf) = cn3 else {
            return XCTFail("Expected .dispatchPrep for compound CN utterance, got \(cn3)")
        }
        XCTAssertEqual(cnTarget.canonicalName, "Microsoft Teams")
        XCTAssertEqual(cnTarget.bundleID, "com.microsoft.teams2")
        XCTAssertEqual(cnClause, "打开 Teams")
        XCTAssertGreaterThanOrEqual(cnConf, 0.9)

        // Subsequent partial for the same utterance must NOT emit duplicate .dispatchPrep.
        let cn4 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_cn",
            text: "打开 Teams 然后给 Yulin 发条消息说晚上一起吃饭吧好不好",
            timestampMonotonic: 10.60
        ))
        XCTAssertEqual(cn4, .dispatchFull)

        // English compound utterance:
        let en1 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_en",
            text: "Open Teams and message",
            timestampMonotonic: 20.00
        ))
        XCTAssertEqual(en1, .hold(reason: "awaiting_clause_stability"))

        let en2 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_en",
            text: "Open Teams and message Yulin",
            timestampMonotonic: 20.12
        ))
        XCTAssertEqual(en2, .hold(reason: "awaiting_clause_stability_window"))

        let en3 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_en",
            text: "Open Teams and message Yulin let's grab dinner tonight",
            timestampMonotonic: 20.30
        ))
        guard case .dispatchPrep(let enTarget, let enClause, _) = en3 else {
            return XCTFail("Expected .dispatchPrep for compound EN utterance, got \(en3)")
        }
        XCTAssertEqual(enTarget.canonicalName, "Microsoft Teams")
        XCTAssertEqual(enTarget.bundleID, "com.microsoft.teams2")
        XCTAssertEqual(enClause, "Open Teams")

        // Prefix rewrite resets stability counter (Chrome -> Teams requires a fresh 2-frame/250ms span).
        let rw1 = dispatcher.evaluatePartial(.init(utteranceID: "u_rw", text: "打开 Chrome 然后", timestampMonotonic: 30.00))
        XCTAssertEqual(rw1, .hold(reason: "awaiting_clause_stability"))
        let rw2 = dispatcher.evaluatePartial(.init(utteranceID: "u_rw", text: "打开 Teams 然后给 Yulin", timestampMonotonic: 30.40))
        XCTAssertEqual(rw2, .hold(reason: "awaiting_clause_stability"), "Rewritten app prefix must reset 2-frame stability")
        let rw3 = dispatcher.evaluatePartial(.init(utteranceID: "u_rw", text: "打开 Teams 然后给 Yulin 发消息", timestampMonotonic: 30.70))
        if case .dispatchPrep(let rwTarget, _, _) = rw3 {
            XCTAssertEqual(rwTarget.canonicalName, "Microsoft Teams")
        } else {
            XCTFail("Expected .dispatchPrep after rewritten prefix stabilized across 2 frames / 300ms, got \(rw3)")
        }
    }

    // MARK: - 4. Guardrail #2: Unresolved / Garbled / Uninstalled Entity Rejected

    func testUnresolvedOrGarbledPartialRejectedWithHoldAndNeverDispatchesPrep() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        // Garbled ASR token "tings" instead of "Teams".
        for step in 0..<4 {
            let decision = dispatcher.evaluatePartial(.init(
                utteranceID: "u_garbled",
                text: "打开 tings 然后给 Yulin 发消息",
                timestampMonotonic: 40.0 + Double(step) * 0.2
            ))
            XCTAssertEqual(decision, .hold(reason: "unresolved_app_entity"), "Garbled 'tings' must ALWAYS be rejected with .hold")
        }

        // Uninstalled app ("Slack" intentionally absent from fixture catalog).
        let uninstalled1 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_uninstalled",
            text: "Open Slack and check general channel",
            timestampMonotonic: 50.0
        ))
        let uninstalled2 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_uninstalled",
            text: "Open Slack and check general channel messages",
            timestampMonotonic: 50.4
        ))
        XCTAssertEqual(uninstalled1, .hold(reason: "unresolved_app_entity"))
        XCTAssertEqual(uninstalled2, .hold(reason: "unresolved_app_entity"))
    }

    // MARK: - 5. Guardrail #4: Negation Guard Returns .brake and Suppresses Prep

    func testNegationGuardReturnsBrakeAndSuppressesPrep() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        let negationSamples = [
            "打开 Teams 算了不要开了",
            "不要打开 Teams",
            "打开 Teams 别开了",
            "open Teams never mind",
            "open Teams cancel that",
            "don't open Teams",
        ]
        for (idx, sample) in negationSamples.enumerated() {
            let uid = "u_neg_\(idx)"
            let d = dispatcher.evaluatePartial(.init(utteranceID: uid, text: sample, timestampMonotonic: 60.0))
            guard case .brake = d else {
                return XCTFail("Expected .brake for negation '\(sample)', got \(d)")
            }
            // Subsequent partials on the same braked utterance stay suppressed.
            let follow = dispatcher.evaluatePartial(.init(
                utteranceID: uid,
                text: "打开 Teams 然后给 Yulin 发消息",
                timestampMonotonic: 60.5
            ))
            guard case .brake = follow else {
                return XCTFail("Braked utterance must stay suppressed, got \(follow)")
            }
        }
    }

    // MARK: - 6. Guardrail #3: Commit-Risk / Side-Effect Utterances Never Produce .dispatchPrep

    func testCommitRiskAndSideEffectUtterancesNeverProduceDispatchPrep() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        let commitRiskSamples = [
            "发送邮件",
            "发送邮件给 Yulin 然后确认",
            "删除文件",
            "删除桌面上的旧文件然后清空废纸篓",
            "send email to Yulin and confirm",
            "delete the project files and exit",
            "点击发送按钮然后关闭窗口",
        ]
        for (idx, sample) in commitRiskSamples.enumerated() {
            let uid = "u_risk_\(idx)"
            let d1 = dispatcher.evaluatePartial(.init(utteranceID: uid, text: sample, timestampMonotonic: 70.0))
            let d2 = dispatcher.evaluatePartial(.init(utteranceID: uid, text: sample, timestampMonotonic: 70.4))
            XCTAssertEqual(d1, .dispatchFull, "Commit-risk utterance '\(sample)' must NEVER produce .dispatchPrep")
            XCTAssertEqual(d2, .dispatchFull, "Commit-risk utterance '\(sample)' must NEVER produce .dispatchPrep on frame 2")
        }
    }

    // MARK: - 7. LocalAppPrepExecutor Deduplication, Safety Blocks, Zero ResponsesClient Calls & Tier-2 Only Injection

    func testLocalAppPrepExecutorDeduplicatesAndRespectsSafetyBlockers() async {
        let clock = JevFakeClock(start: 200.0)
        let recorder = JevLaunchRecorder()
        let executor = LocalAppPrepExecutor(
            launcher: { target in
                clock.advance(ms: 85.0)
                recorder.record(target)
            },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )
        let teams = LocalPrepAppTarget(
            canonicalName: "Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            appURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app"),
            matchedAlias: "teams"
        )

        // Blocked during pending confirm review.
        let blockedReview = await executor.executePrep(
            target: teams,
            utteranceID: "u_block_1",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext(hasPendingConfirmReview: true)
        )
        XCTAssertEqual(blockedReview, .blocked(reason: "pending_confirm_review"))
        XCTAssertEqual(recorder.count, 0)

        // Blocked during physical takeover.
        let blockedTakeover = await executor.executePrep(
            target: teams,
            utteranceID: "u_block_2",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext(isPhysicalTakeoverActive: true)
        )
        XCTAssertEqual(blockedTakeover, .blocked(reason: "physical_takeover"))
        XCTAssertEqual(recorder.count, 0)

        // Blocked when ExecutionPermit blocks interactive dispatches.
        let blockedPermit = await executor.executePrep(
            target: teams,
            utteranceID: "u_block_3",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext(executionPermitBlocksInteractive: true)
        )
        XCTAssertEqual(blockedPermit, .blocked(reason: "execution_permit_blocked"))
        XCTAssertEqual(recorder.count, 0)

        // Clean execution succeeds once and records exact CompletedPrepRecord.
        let ok = await executor.executePrep(
            target: teams,
            utteranceID: "u_exec",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext()
        )
        guard case .executed(let record) = ok else {
            return XCTFail("Expected .executed, got \(ok)")
        }
        XCTAssertEqual(record.appName, "Microsoft Teams")
        XCTAssertEqual(record.bundleID, "com.microsoft.teams2")
        XCTAssertEqual(record.utteranceID, "u_exec")
        XCTAssertEqual(record.durationMs, 85.0, accuracy: 0.1)
        XCTAssertEqual(recorder.count, 1)

        // Duplicate call for same (utteranceID, bundleID) is deduplicated cleanly.
        let dup = await executor.executePrep(
            target: teams,
            utteranceID: "u_exec",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext()
        )
        XCTAssertEqual(dup, .skippedDuplicate(utteranceID: "u_exec", bundleID: "com.microsoft.teams2"))
        XCTAssertEqual(recorder.count, 1, "Same app must launch at most once per utterance")

        // Verify exact Tier-2 notice formatting (2.1s elapsed).
        clock.advance(ms: 2100.0)
        XCTAssertEqual(
            record.tier2ContextLine(nowMonotonic: clock.now),
            "[Prep executed: Opened Microsoft Teams locally 2.1s ago while user was speaking; inspect the current screenshot and continue directly with the remaining instruction without re-opening it.]"
        )
    }

    @MainActor
    func testDesktopSessionPrepExecutesZeroLLMCallsAndInjectsOnlyIntoTier2DynamicContext() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let streamRecorder = JevResponsesStreamRecorder()
        let launchRecorder = JevLaunchRecorder()
        let clock = JevFakeClock(start: 500.0)
        let frame = try makeSolidFrame(displayID: 702)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "jev-prep-tier2-test",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await streamRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())
        let prepExecutor = LocalAppPrepExecutor(
            launcher: { target in
                clock.advance(ms: 100.0)
                launchRecorder.record(target)
            },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 702) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: dispatcher,
            localAppPrepExecutor: prepExecutor
        )
        session.monotonicNowProvider = { clock.now }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // Mid-utterance continuous partials trigger local NSWorkspace prep with ZERO ResponsesClient calls.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prep_1")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.userTranscript("打开 Teams 然后", isFinal: false), telemetryUtteranceID: "u_prep_1")
        XCTAssertEqual(launchRecorder.count, 0, "Frame 1 must wait for 2-frame stability")

        clock.advance(ms: 300)
        session.dispatchEventForTesting(
            .userTranscript("打开 Teams 然后给 Yulin 发条消息说晚上一起吃饭吧", isFinal: false),
            telemetryUtteranceID: "u_prep_1"
        )
        let prepRan = await waitUntil { launchRecorder.count == 1 }
        XCTAssertTrue(prepRan, "Stable 2-frame compound partial must launch Microsoft Teams locally")
        XCTAssertEqual(launchRecorder.targets.first?.canonicalName, "Microsoft Teams")

        // Critical invariant: ZERO LLM requests & untouched previous_response_id during Prep!
        let reqCountDuringPrep = await streamRecorder.requestCount()
        let prevRespIDDuringPrep = await responsesClient.currentServerResponseID()
        XCTAssertEqual(reqCountDuringPrep, 0, "LocalAppPrepExecutor MUST NEVER invoke ResponsesClient")
        XCTAssertNil(prevRespIDDuringPrep, "LocalAppPrepExecutor MUST NEVER mutate previous_response_id")

        // Advance 2.1s before Final arrives.
        clock.advance(ms: 2100)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_prep_1")
        session.dispatchEventForTesting(
            .userTranscript("打开 Teams 然后给 Yulin 发条消息说晚上一起吃饭吧", isFinal: true),
            telemetryUtteranceID: "u_prep_1"
        )

        let turnSent = await waitUntil { await streamRecorder.requestCount() == 1 }
        XCTAssertTrue(turnSent, "Final utterance must submit formal turn")

        let decodedBody = try await streamRecorder.decodedBody(at: 0)
        let instructions = (decodedBody["instructions"] as? String) ?? ""
        let rawBody = await streamRecorder.rawBodyText(at: 0)

        // Tier-1 static instructions remain 100% untouched & app-agnostic (93.7% KV cache intact).
        XCTAssertFalse(instructions.contains("[Prep executed:"), "Tier-1 static system prompt must NEVER contain Prep notices")
        XCTAssertFalse(instructions.contains("Microsoft Teams"), "Tier-1 static system prompt must remain app-agnostic")

        // Tier-2 dynamic user turn header carries the exact Prep notice.
        XCTAssertTrue(
            rawBody.contains("[Prep executed: Opened Microsoft Teams locally 2.1s ago while user was speaking; inspect the current screenshot and continue directly with the remaining instruction without re-opening it.]"),
            "Tier-2 dynamic context must inject the exact [Prep executed: ...] line"
        )

        let rawHandle = await streamRecorder.handle(at: 0)
        let handle = try XCTUnwrap(rawHandle)
        await handle.yieldSSE(sseCompletedPayload(responseID: "resp_prep_1", deltas: ["stop\n"]))
        await handle.finish()
        let turnDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(turnDone)

        // Verify executionPermit blockers prevent prep in DesktopSession.
        session.executionPermit.addBlocker(.pendingApproval)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prep_blocked")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.userTranscript("打开 Teams 然后", isFinal: false), telemetryUtteranceID: "u_prep_blocked")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.userTranscript("打开 Teams 然后查消息", isFinal: false), telemetryUtteranceID: "u_prep_blocked")
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(launchRecorder.count, 1, "Pending confirm approval blocker must prevent local prep launch")
        session.executionPermit.removeBlocker(.pendingApproval)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let prepExecuted = records.first { ($0["name"] as? String) == "voice.jev_prep_executed" }
        XCTAssertEqual(prepExecuted?["app_name"] as? String, "Microsoft Teams")
        XCTAssertEqual(prepExecuted?["utterance_id"] as? String, "u_prep_1")
        let prepBlocked = records.first { ($0["name"] as? String) == "voice.jev_prep_blocked" }
        XCTAssertEqual(prepBlocked?["reason"] as? String, "pending_confirm_review")
    }

    // MARK: - 8. Phase 0B: TTFT-4.1 Pure tail_append Does Not Trip 2-Strike 35s Cooldown Breaker

    @MainActor
    func testTTFT41PureTailAppendDoesNotTripBreakerWhileTrueLexicalRewriteStillTripsIt() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_JEV_PREP_ENABLED": "0"])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = JevResponsesStreamRecorder()
        let clock = JevFakeClock(start: 3000.0)
        let frame = try makeSolidFrame(displayID: 703)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "jev-tail-append-test",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 703) },
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { clock.now }
        session.activeDisplayIDProviderForTesting = { 703 }
        session.frontmostWindowIDProviderForTesting = { _ in 703 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        var expectedReqs = 0

        // Utterance 1 & 2: Two consecutive pure tail_append mismatches MUST NOT increment streak or arm 35s cooldown!
        let tailAppendCases: [(uid: String, partial: String, finalText: String)] = [
            ("u_tail_1", "打开 Teams", "打开 Teams 然后给 Yulin 发消息"),
            ("u_tail_2", "Open Teams", "Open Teams and message Yulin"),
        ]
        for tc in tailAppendCases {
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: tc.uid)
            session.dispatchEventForTesting(.userTranscript(tc.partial, isFinal: false), telemetryUtteranceID: tc.uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: tc.uid)
            expectedReqs += 1
            let specStarted = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(specStarted, "Speculation must launch for \(tc.uid)")

            session.dispatchEventForTesting(.userTranscript(tc.finalText, isFinal: true), telemetryUtteranceID: tc.uid)
            expectedReqs += 1
            let fbStarted = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(fbStarted, "Invalid promotion on tail_append must safely decline and run formal fallback")
            let rawFb = await recorder.handle(at: expectedReqs - 1)
            let fb = try XCTUnwrap(rawFb)
            await fb.yieldSSE(sseCompletedPayload(responseID: "resp_\(tc.uid)", deltas: ["stop\n"]))
            await fb.finish()
            let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(done)

            XCTAssertEqual(session.speculativeMismatchStreak, 0, "Pure tail_append must NEVER increment mismatch streak")
            XCTAssertNil(session.speculativeMismatchCooldownUntil, "Pure tail_append must NEVER trip 35s cooldown")
        }

        // Utterance 3 & 4: Two true lexical_rewrite mismatches MUST still trip the 2-strike 35s breaker!
        let lexicalCases: [(uid: String, partial: String, finalText: String, expectedStreak: Int)] = [
            ("u_lex_1", "打开 Teams", "打开 Chrome", 1),
            ("u_lex_2", "打开日历", "打开备忘录", 2),
        ]
        for tc in lexicalCases {
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: tc.uid)
            session.dispatchEventForTesting(.userTranscript(tc.partial, isFinal: false), telemetryUtteranceID: tc.uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: tc.uid)
            expectedReqs += 1
            let specStarted = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(specStarted)

            session.dispatchEventForTesting(.userTranscript(tc.finalText, isFinal: true), telemetryUtteranceID: tc.uid)
            expectedReqs += 1
            let fbStarted = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(fbStarted)
            let rawFb = await recorder.handle(at: expectedReqs - 1)
            let fb = try XCTUnwrap(rawFb)
            await fb.yieldSSE(sseCompletedPayload(responseID: "resp_\(tc.uid)", deltas: ["stop\n"]))
            await fb.finish()
            let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(done)

            XCTAssertEqual(session.speculativeMismatchStreak, tc.expectedStreak)
        }
        XCTAssertNotNil(session.speculativeMismatchCooldownUntil, "2 true lexical_rewrite strikes must trip 35s cooldown")

        // Verify contradiction tail ("打开 Teams" -> "打开 Teams 算了不要开了") is NOT classified as pure tail_append.
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 然后给 Yulin 发消息"
            ),
            .tailAppend
        )
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 算了不要开了"
            ),
            .lexicalRewrite
        )

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let tailOutcomes = records.filter {
            ($0["name"] as? String) == "speculative.outcome"
                && ($0["speculative_mismatch_kind"] as? String) == "tail_append"
        }
        XCTAssertEqual(tailOutcomes.count, 2, "Both pure tail_append misses must emit speculative_mismatch_kind=tail_append")
    }

    // MARK: - 9. Phase 3: Active-Turn STEER_COALESCE + Immediate Urgent Brake Bypass

    @MainActor
    func testActiveTurnSteerCoalesceMergesIncompleteConnectorFragmentAndBrakeBypassesImmediately() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"])
        let telemetry = TelemetryLogger(enabledOverride: false)
        let recorder = JevResponsesStreamRecorder()
        let clock = JevFakeClock(start: 4000.0)
        let frame = try makeSolidFrame(displayID: 704)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "jev-steer-coalesce-test",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog(), steerCoalesceWindowMs: 650.0)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 704) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: dispatcher
        )
        session.monotonicNowProvider = { clock.now }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 320, frameCount: 16)

        // Start an active turn and emit an acted visual command so follow-up voice routes to `.steer` (not `.merge`).
        session.dispatchEventForTesting(.userTranscript("Draw a red circle", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "turn1")
        let turn1Started = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(turn1Started)
        let rawHandle1 = await recorder.handle(at: 0)
        let handle1 = try XCTUnwrap(rawHandle1)
        await handle1.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_t1\"}}\n\n")
        await handle1.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 200,200:working\\n\"}\n\n")
        let acted = await waitUntil { !state.floatingLabels.isEmpty }
        XCTAssertTrue(acted)

        // Fragment 1 ends on an incomplete connector ("然后帮我") -> held cleanly inside STEER_COALESCE!
        session.dispatchEventForTesting(.userTranscript("然后帮我", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "steer_1")
        XCTAssertTrue(session.isSteerCoalesceTimerArmedForTesting, "Incomplete trailing connector must arm bounded coalesce hold")
        XCTAssertEqual(session.steeringInbox.pending.count, 0, "Incomplete fragment must not enqueue an immediate half-turn")
        let countWhileHeld = await recorder.requestCount()
        XCTAssertEqual(countWhileHeld, 1, "No premature continuation turn should launch while coalescing")

        // Fragment 2 completes the clause 150ms later -> merges into ONE clean steering continuation turn!
        clock.advance(ms: 150)
        session.dispatchEventForTesting(.userTranscript("发给 Yulin 说晚上见", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "steer_2")
        XCTAssertFalse(session.isSteerCoalesceTimerArmedForTesting)

        let steerTurnSent = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(steerTurnSent, "Coalesced steering must launch ONE single continuation turn")
        let steerBody = await recorder.rawBodyText(at: 1)
        XCTAssertTrue(steerBody.contains("然后帮我发给 Yulin 说晚上见"), "Coalesced steering must contain merged fragments")

        // Now verify urgent brake ("停" / "stop" / "别发") bypasses active STEER_COALESCE immediately!
        let rawHandle2 = await recorder.handle(at: 1)
        let handle2 = try XCTUnwrap(rawHandle2)
        await handle2.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_t2\"}}\n\n")
        await handle2.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 220,220:step2\\n\"}\n\n")
        let step2Acted = await waitUntil { state.floatingLabels.contains(where: { $0.text == "step2" }) }
        XCTAssertTrue(step2Acted)

        // Hold a substantive incomplete English steering fragment ("change the recipient and then"),
        // then verify urgent brake "别发" bypasses active STEER_COALESCE immediately (< 40ms)!
        session.dispatchEventForTesting(.userTranscript("change the recipient and then", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "steer_3")
        XCTAssertTrue(session.isSteerCoalesceTimerArmedForTesting)

        let brakeStart = CFAbsoluteTimeGetCurrent()
        session.dispatchEventForTesting(.userTranscript("别发", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "brake_now")
        let brakeElapsedMs = (CFAbsoluteTimeGetCurrent() - brakeStart) * 1000.0

        XCTAssertLessThan(brakeElapsedMs, 40.0, "Urgent brake must bypass STEER_COALESCE in <40ms")
        XCTAssertFalse(session.isSteerCoalesceTimerArmedForTesting, "Brake must cancel pending coalesce timer immediately")
        XCTAssertFalse(dispatcher.hasPendingSteerCoalesce, "Brake must clear buffered coalesce fragments immediately")
        XCTAssertTrue(session.executionPermit.isRevoked, "Brake must immediately revoke ExecutionPermit")

        // Also check unit-level urgent brakes ("停", "stop", "别发").
        for brakeWord in ["停", "stop", "别发"] {
            _ = dispatcher.evaluateActiveTurnSteerFragment("然后帮我", utteranceID: "b_pre", now: 5000.0)
            XCTAssertTrue(dispatcher.hasPendingSteerCoalesce)
            let res = dispatcher.evaluateActiveTurnSteerFragment(brakeWord, utteranceID: "b_word", now: 5000.1)
            XCTAssertEqual(res, .brake(reason: "active_turn_brake"), "'\(brakeWord)' must immediately return .brake")
            XCTAssertFalse(dispatcher.hasPendingSteerCoalesce, "'\(brakeWord)' must immediately clear coalesce buffer")
        }
    }

    @MainActor
    func testActiveTurnSteerCoalesceFlushesOnBoundedWindowExpiryAndShadowModeNeverExecutesPrep() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        // Part A: Shadow mode evaluates partials & emits `voice.jev_shadow_eval` but NEVER launches apps.
        let shadowCfg = makeTestEnvConfig(extra: [
            "SKYDIVE_JEV_MODE": "shadow",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
        ])
        let telemetry = TelemetryLogger(config: shadowCfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let launchRecorder = JevLaunchRecorder()
        let streamRecorder = JevResponsesStreamRecorder()
        let clock = JevFakeClock(start: 8000.0)
        let frame = try makeSolidFrame(displayID: 705)

        let responsesClient = ResponsesClient(
            config: shadowCfg,
            model: "gpt-4.1",
            sessionID: "jev-shadow-test",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await streamRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let shadowSession = DesktopSession(
            state: state,
            config: shadowCfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 705) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: JevClauseDispatcher(catalog: Self.makeInstalledCatalog()),
            localAppPrepExecutor: LocalAppPrepExecutor(
                launcher: { target in launchRecorder.record(target) },
                monotonicNowProvider: { clock.now }
            )
        )
        shadowSession.monotonicNowProvider = { clock.now }
        await shadowSession.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening
        shadowSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_shadow")
        clock.advance(ms: 200)
        shadowSession.dispatchEventForTesting(.userTranscript("打开 Teams 然后", isFinal: false), telemetryUtteranceID: "u_shadow")
        clock.advance(ms: 300)
        shadowSession.dispatchEventForTesting(.userTranscript("打开 Teams 然后给 Yulin 发消息", isFinal: false), telemetryUtteranceID: "u_shadow")
        clock.advance(ms: 500)
        shadowSession.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_shadow")
        shadowSession.dispatchEventForTesting(.userTranscript("打开 Teams 然后给 Yulin 发消息", isFinal: true), telemetryUtteranceID: "u_shadow")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(launchRecorder.count, 0, "Shadow mode MUST NEVER launch any app locally")
        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        XCTAssertTrue(
            records.contains {
                ($0["name"] as? String) == "voice.jev_shadow_eval"
                    && ($0["mode"] as? String) == "shadow"
                    && ($0["decision"] as? String) == "dispatch_prep"
            },
            "Shadow mode must emit voice.jev_shadow_eval with decision=dispatch_prep"
        )
        XCTAssertTrue(
            records.contains {
                ($0["name"] as? String) == "voice.partial_clause_timeline"
                    && ($0["utterance_id"] as? String) == "u_shadow"
                    && (($0["first_actionable_prefix_before_eos_ms"] as? Double) ?? 0) > 0
            },
            "DesktopSession must emit voice.partial_clause_timeline fallback when transport does not emit it"
        )

        // Part B: Bounded coalesce timer automatically flushes when no follow-up fragment arrives.
        let activeCfg = makeTestEnvConfig(extra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"])
        let activeRecorder = JevResponsesStreamRecorder()
        let activeClient = ResponsesClient(
            config: activeCfg,
            model: "gpt-4.1",
            sessionID: "jev-coalesce-expiry-test",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await activeRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let (state2, cleanup2) = try makeIsolatedState()
        defer { cleanup2() }
        let activeSession = DesktopSession(
            state: state2,
            config: activeCfg,
            realtime: activeClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 705) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: JevClauseDispatcher(catalog: Self.makeInstalledCatalog(), steerCoalesceWindowMs: 60.0)
        )
        await activeSession.wireRealtimeEventsForTesting()
        state2.isVoiceActive = true
        state2.phase = .listening
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 320, frameCount: 16)

        activeSession.dispatchEventForTesting(.userTranscript("Draw a circle", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "t_exp")
        let started = await waitUntil { await activeRecorder.requestCount() == 1 }
        XCTAssertTrue(started)
        let rawH = await activeRecorder.handle(at: 0)
        let h = try XCTUnwrap(rawH)
        await h.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_exp\"}}\n\n")
        await h.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 200,200:go\\n\"}\n\n")
        let acted = await waitUntil { !state2.floatingLabels.isEmpty }
        XCTAssertTrue(acted)

        activeSession.dispatchEventForTesting(.userTranscript("然后帮我", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "steer_exp")
        XCTAssertTrue(activeSession.isSteerCoalesceTimerArmedForTesting)

        let flushed = await waitUntil(timeoutSeconds: 2.0) { await activeRecorder.requestCount() == 2 }
        XCTAssertTrue(flushed, "Bounded coalesce window must flush buffered steering automatically on timeout")
        let body = await activeRecorder.rawBodyText(at: 1)
        XCTAssertTrue(body.contains("然后帮我"))
    }

    // MARK: - 10. Phase 0A: Continuous Mid-Utterance Partial Telemetry (Zero 160ms Silence Required)

    func testContinuousMidUtterancePartialTelemetryEmitsActionableLeadWithout160msTrailingSilence() async throws {
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let clock = JevFakeClock(start: 6000.0)
        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_TELEMETRY_TEXT": "1"])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, keepTextOverride: true, eventsFileURL: telemetryURL)
        let speechDetector = JevStubSpeechDetector(probs: Array(repeating: 0.95, count: 40))

        let vadCfg = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            silenceDurationMs: 200,
            minSpeechMs: 120,
            preRollChunks: 1,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                idleDormancySeconds: 0
            ),
            headersOverride: { ["api-key": "test-key"] },
            outboundSenderOverride: { _ in },
            speechDetector: speechDetector,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )

        try await client.connect()
        await client.handleServerEventJSON("{\"type\":\"session.created\",\"session\":{\"id\":\"s_phase0a\"}}")
        await client.handleServerEventJSON("{\"type\":\"session.updated\",\"session\":{\"id\":\"s_phase0a\",\"audio\":{\"input\":{\"transcription\":{\"model\":\"azure-streaming-asr\"}}}}}")

        let voiced = makeSinePCM16(durationMs: 40, targetRMS: 0.06)

        // Continuous voiced speech with ZERO 160ms silence gaps!
        // t = 6000.0 -> speech onset
        await client.appendAudioPCM16(voiced)
        clock.advance(ms: 200)
        await client.appendAudioPCM16(voiced)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.intermediate\",\"item_id\":\"item_c1\",\"intermediate\":\"打开\"}")

        clock.advance(ms: 200)
        await client.appendAudioPCM16(voiced)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.intermediate\",\"item_id\":\"item_c1\",\"intermediate\":\"打开 Teams\"}")

        // t = 6000.6 -> continuous mid-utterance partial crosses connector boundary with 0ms trailing silence!
        clock.advance(ms: 200)
        await client.appendAudioPCM16(voiced)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.intermediate\",\"item_id\":\"item_c1\",\"intermediate\":\"打开 Teams 然后\"}")

        // Speaker continues talking uninterrupted for another 1.4 seconds before EOS commit!
        clock.advance(ms: 600)
        await client.appendAudioPCM16(voiced)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.intermediate\",\"item_id\":\"item_c1\",\"intermediate\":\"打开 Teams 然后给 Yulin 发条消息\"}")

        clock.advance(ms: 800)
        await client.appendAudioPCM16(voiced)
        try await client.commitAudioBuffer()

        clock.advance(ms: 200)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.completed\",\"item_id\":\"item_c1\",\"transcript\":\"打开 Teams 然后给 Yulin 发条消息\"}")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)

        // Legacy `voice.partial_shadow_eval` still preserves exact 160ms silence semantics (`had_stable_partial == false`).
        let shadowEval = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.partial_shadow_eval" })
        XCTAssertEqual(shadowEval["had_stable_partial"] as? Bool, false, "Legacy firstStablePartialAt semantics must stay intact")

        // New Phase 0A `voice.partial_clause_timeline` captures continuous mid-utterance lead before EOS!
        let timeline = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.partial_clause_timeline" })
        XCTAssertEqual(timeline["partial_revision_count"] as? Int, 4)
        XCTAssertEqual(timeline["had_actionable_clause"] as? Bool, true)
        XCTAssertNotNil(timeline["first_partial_at"] as? Double)
        XCTAssertNotNil(timeline["first_actionable_clause_at"] as? Double)
        let leadBeforeEOSMs = try XCTUnwrap(timeline["first_actionable_prefix_before_eos_ms"] as? Double)
        XCTAssertGreaterThanOrEqual(leadBeforeEOSMs, 1390.0, "Continuous speech must report positive lead before EOS without 160ms silence")
        let durationMs = try XCTUnwrap(timeline["utterance_duration_ms"] as? Double)
        XCTAssertGreaterThanOrEqual(durationMs, 1990.0)
        XCTAssertEqual(timeline["clause_prefix_candidate"] as? String, "打开 Teams")
        XCTAssertEqual(timeline["clause_prefix_matched_final"] as? Bool, true)
    }

    func testPartialClauseTimelineRedactsCandidateWhenTelemetryKeepTextDisabled() async throws {
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let clock = JevFakeClock(start: 7000.0)
        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_TELEMETRY_TEXT": "0"])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, keepTextOverride: false, eventsFileURL: telemetryURL)
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0
            ),
            headersOverride: { ["api-key": "test-key"] },
            outboundSenderOverride: { _ in },
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )

        try await client.connect()
        await client.handleServerEventJSON("{\"type\":\"session.created\",\"session\":{\"id\":\"s_pii\"}}")
        await client.handleServerEventJSON("{\"type\":\"session.updated\",\"session\":{\"id\":\"s_pii\",\"audio\":{\"input\":{\"transcription\":{\"model\":\"azure-streaming-asr\"}}}}}")

        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.intermediate\",\"item_id\":\"item_p1\",\"intermediate\":\"打开 Teams 然后给老板发消息\"}")
        clock.advance(ms: 900)
        try await client.commitAudioBuffer()
        clock.advance(ms: 150)
        await client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.completed\",\"item_id\":\"item_p1\",\"transcript\":\"打开 Teams 然后给老板发消息\"}")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let timeline = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.partial_clause_timeline" })
        let candidate = try XCTUnwrap(timeline["clause_prefix_candidate"] as? String)
        XCTAssertTrue(candidate.hasPrefix("<redacted:"), "PII must be redacted when keepText == false; got: \(candidate)")
        XCTAssertFalse(candidate.contains("Teams"))
    }

    // MARK: - 11. Optional On-Device SLM Timeout & Safety Guardrails

    func testOptionalSLMScorerRespectsTimeoutBudgetAndCannotInventUnverifiedPrep() async {
        // Slow SLM (> 40ms budget) falls back immediately to deterministic hold without hanging.
        let slowScorer = JevSlowMockScorer(delayMs: 250, result: .dispatchFull)
        let slowDispatcher = JevClauseDispatcher(
            catalog: Self.makeInstalledCatalog(),
            slmEnabled: true,
            slmTimeoutMs: 35.0,
            semanticScorer: slowScorer
        )
        let start = CFAbsoluteTimeGetCurrent()
        let decision = await slowDispatcher.evaluatePartialAsync(.init(
            utteranceID: "u_slm_timeout",
            text: "打开",
            timestampMonotonic: 100.0
        ))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertEqual(decision, .hold(reason: "awaiting_app_name"))
        XCTAssertLessThan(elapsedMs, 150.0, "SLM timeout must fall back promptly without waiting for slow scorer")

        // Rogue SLM attempting to invent `.dispatchPrep` on ambiguous hold is blocked by safety post-check.
        let fakeTarget = LocalPrepAppTarget(
            canonicalName: "FakeApp",
            bundleID: "com.fake.app",
            appURL: URL(fileURLWithPath: "/Applications/FakeApp.app"),
            matchedAlias: "fake"
        )
        let rogueScorer = JevSlowMockScorer(
            delayMs: 1,
            result: .dispatchPrep(appTarget: fakeTarget, clauseText: "打开", confidence: 0.99)
        )
        let guardedDispatcher = JevClauseDispatcher(
            catalog: Self.makeInstalledCatalog(),
            slmEnabled: true,
            slmTimeoutMs: 80.0,
            semanticScorer: rogueScorer
        )
        let guarded = await guardedDispatcher.evaluatePartialAsync(.init(
            utteranceID: "u_slm_rogue",
            text: "打开",
            timestampMonotonic: 100.0
        ))
        XCTAssertEqual(guarded, .hold(reason: "awaiting_app_name"), "SLM must never bypass deterministic Prep guardrails")
    }

    // MARK: - 12. Round-1 Adversarial Review Negative Controls (Fixes 1–7)

    @MainActor
    func testFix1ColdCatalogNeverBlocksHotPathAndOffModePerformsZeroDiskScan() async throws {
        final class ScanCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }

        let scans = ScanCounter()
        let coldCatalog = LocalInstalledAppCatalog(asyncLoader: {
            scans.increment()
            Thread.sleep(forTimeInterval: 0.20)
            return [
                InstalledAppRecord(
                    canonicalName: "Microsoft Teams",
                    bundleID: "com.microsoft.teams2",
                    appURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app")
                )
            ]
        })

        // Hot-path lookup on cold catalog MUST return nil non-blockingly with 0 disk scans.
        let t0 = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(coldCatalog.isLoaded)
        XCTAssertNil(coldCatalog.resolve(appName: "Teams"))
        XCTAssertNil(coldCatalog.matchLeadingApp(in: "Teams 然后发消息"))
        let hotElapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertLessThan(hotElapsedMs, 10.0, "Cold catalog hot-path lookup must never block")
        XCTAssertEqual(scans.value, 0, "Cold catalog hot-path lookup must perform zero disk scans")

        // SKYDIVE_JEV_MODE=off performs zero catalog scan during session startup and partial evaluation.
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let offCfg = makeTestEnvConfig(extra: ["SKYDIVE_JEV_MODE": "off", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"])
        let offDispatcher = JevClauseDispatcher(catalog: coldCatalog)
        let frame = try makeSolidFrame(displayID: 711)
        let offSession = DesktopSession(
            state: state,
            config: offCfg,
            realtime: ResponsesClient(
                config: offCfg,
                model: "gpt-4.1",
                sessionID: "jev-off-mode-test",
                telemetry: TelemetryLogger(enabledOverride: false),
                headersProviderOverride: { ["api-key": "test-key"] },
                streamExecutorOverride: { _ in
                    ResponsesHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { $0.finish() })
                }
            ),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 711) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: offDispatcher
        )
        state.isVoiceActive = true
        state.phase = .listening
        offSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_off")
        offSession.dispatchEventForTesting(.userTranscript("打开 Teams 然后给 Yulin 发消息", isFinal: false), telemetryUtteranceID: "u_off")
        XCTAssertEqual(scans.value, 0, "SKYDIVE_JEV_MODE=off must perform zero disk scans")

        // Explicit background preload runs asynchronously and publishes immutable snapshot cleanly.
        let preloadDone = expectation(description: "catalog background preload finishes")
        coldCatalog.preloadInBackground(qos: .utility) {
            preloadDone.fulfill()
        }
        await fulfillment(of: [preloadDone], timeout: 2.0)
        XCTAssertEqual(scans.value, 1, "preloadInBackground must scan exactly once")
        XCTAssertTrue(coldCatalog.isLoaded)
        XCTAssertEqual(coldCatalog.resolve(appName: "Teams")?.bundleID, "com.microsoft.teams2")
    }

    func testFix2NonConsecutiveRetractedPartialResetsStabilityAndHard250msFloorCannotBeWeakened() {
        // Attempting to weaken floors below 2 frames / 250ms MUST be clamped to >= 2 and >= 250ms.
        let dispatcher = JevClauseDispatcher(
            catalog: Self.makeInstalledCatalog(),
            minStableFrames: 1,
            minStabilitySpanMs: 10.0
        )
        XCTAssertEqual(dispatcher.minStableFrames, 2)
        XCTAssertEqual(dispatcher.minStabilitySpanMs, 250.0, accuracy: 1e-6)

        // Entity retraction ("打开 Teams 然后" -> "打开" -> "打开 Teams 然后") MUST reset stability!
        let f1 = dispatcher.evaluatePartial(.init(utteranceID: "u_retract", text: "打开 Teams 然后", timestampMonotonic: 10.00))
        XCTAssertEqual(f1, .hold(reason: "awaiting_clause_stability"))

        let retracted = dispatcher.evaluatePartial(.init(utteranceID: "u_retract", text: "打开", timestampMonotonic: 10.10))
        XCTAssertEqual(retracted, .hold(reason: "awaiting_app_name"))

        // Even though 400ms passed since f1, the retracted frame broke consecutive stability -> MUST restart at frame 1!
        let f3 = dispatcher.evaluatePartial(.init(utteranceID: "u_retract", text: "打开 Teams 然后给 Yulin 发消息", timestampMonotonic: 10.40))
        XCTAssertEqual(f3, .hold(reason: "awaiting_clause_stability"), "Retracted partial must reset consecutive 2-frame counter")

        // 150ms after f3 (< 250ms hard floor) -> still held.
        let f4 = dispatcher.evaluatePartial(.init(utteranceID: "u_retract", text: "打开 Teams 然后给 Yulin 发消息", timestampMonotonic: 10.55))
        XCTAssertEqual(f4, .hold(reason: "awaiting_clause_stability_window"), "Hard >=250ms floor must hold at 150ms")

        // 260ms after f3 -> now genuinely 2+ consecutive frames spanning >= 250ms -> dispatches!
        let f5 = dispatcher.evaluatePartial(.init(utteranceID: "u_retract", text: "打开 Teams 然后给 Yulin 发消息", timestampMonotonic: 10.66))
        if case .dispatchPrep(let target, _, _) = f5 {
            XCTAssertEqual(target.bundleID, "com.microsoft.teams2")
        } else {
            XCTFail("Expected .dispatchPrep after fresh 260ms consecutive span, got \(f5)")
        }

        // Non-open diversion ("打开 Teams 然后" -> "查一下天气" -> "打开 Teams 然后") also resets stability.
        _ = dispatcher.evaluatePartial(.init(utteranceID: "u_divert", text: "打开 Teams 然后", timestampMonotonic: 20.00))
        _ = dispatcher.evaluatePartial(.init(utteranceID: "u_divert", text: "查一下天气", timestampMonotonic: 20.10))
        let afterDivert = dispatcher.evaluatePartial(.init(utteranceID: "u_divert", text: "打开 Teams 然后发消息", timestampMonotonic: 20.50))
        XCTAssertEqual(afterDivert, .hold(reason: "awaiting_clause_stability"))
    }

    @MainActor
    func testFix3LiveSafetyBoundaryComposingResetGenerationAlreadyFrontmostAndReceiptBarrier() async throws {
        let clock = JevFakeClock(start: 300.0)
        let launches = JevLaunchRecorder()
        let teams = LocalPrepAppTarget(
            canonicalName: "Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            appURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app"),
            matchedAlias: "teams"
        )

        // Part A: Live safety re-evaluation flips `isTextComposing = true` right at the launch boundary!
        final class FlipCounter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            func next() -> Int { lock.withLock { calls += 1; return calls } }
        }
        let flip = FlipCounter()
        let liveExecutor = LocalAppPrepExecutor(
            launcher: { target in launches.record(target) },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )
        let blockedAtLaunch = await liveExecutor.executePrep(
            target: teams,
            utteranceID: "u_compose_race",
            clauseText: "打开 Teams",
            safetyProvider: {
                // First call (entry): safe; second call (launch boundary): user started typing in Composer!
                let n = flip.next()
                return PrepSafetyContext(isTextComposing: n >= 2)
            }
        )
        XCTAssertEqual(blockedAtLaunch, .blocked(reason: "text_composing"))
        XCTAssertEqual(launches.count, 0, "Flipping isTextComposing at launch boundary MUST prevent app activation")

        // Part B: Already-frontmost app skips openApplication, records cleanly, and does NOT invalidate prewarmedFrame.
        let frontmostLaunches = JevLaunchRecorder()
        let frontmostExecutor = LocalAppPrepExecutor(
            launcher: { target in frontmostLaunches.record(target) },
            frontmostBundleIDProvider: { "com.microsoft.teams2" },
            monotonicNowProvider: { clock.now }
        )
        let alreadyFront = await frontmostExecutor.executePrep(
            target: teams,
            utteranceID: "u_already_front",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext()
        )
        guard case .skippedAlreadyFrontmost(let frontRecord) = alreadyFront else {
            return XCTFail("Expected .skippedAlreadyFrontmost, got \(alreadyFront)")
        }
        XCTAssertTrue(frontRecord.alreadyFrontmost)
        XCTAssertEqual(frontmostLaunches.count, 0, "Already-frontmost app must NEVER invoke openApplication")

        // Part C: Late completion after `resetAll()` (generation mismatch) MUST be ignored cleanly.
        let resetExecutor = LocalAppPrepExecutor(
            launcher: { target in
                try? await Task.sleep(nanoseconds: 40_000_000)
                launches.record(target)
            },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )
        let inFlightTask = Task {
            await resetExecutor.executePrep(
                target: teams,
                utteranceID: "u_gen_reset",
                clauseText: "打开 Teams",
                safety: PrepSafetyContext()
            )
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
        resetExecutor.resetAll()
        let postResetOutcome = await inFlightTask.value
        XCTAssertEqual(postResetOutcome, .blocked(reason: "stale_generation_or_cancelled"))
        XCTAssertTrue(resetExecutor.peekCompletedPreps(forUtteranceID: "u_gen_reset").isEmpty, "Stale completion after resetAll must never pollute receipts")

        // Part D: Speculative receipt barrier consumes ONLY exact peeked records, preserving unseen late records.
        let barrierExecutor = LocalAppPrepExecutor(
            launcher: { _ in },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )
        let chrome = LocalPrepAppTarget(
            canonicalName: "Google Chrome",
            bundleID: "com.google.Chrome",
            appURL: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
            matchedAlias: "chrome"
        )
        _ = await barrierExecutor.executePrep(target: teams, utteranceID: "u_barrier", clauseText: "打开 Teams", safety: PrepSafetyContext())
        let peekedForSpec = barrierExecutor.peekCompletedPreps(forUtteranceID: "u_barrier")
        XCTAssertEqual(peekedForSpec.count, 1)

        // Second prep completes AFTER speculative header was already constructed.
        clock.advance(ms: 100)
        _ = await barrierExecutor.executePrep(target: chrome, utteranceID: "u_barrier", clauseText: "打开 Chrome", safety: PrepSafetyContext())

        // Promotion consumes ONLY `peekedForSpec` (Teams), leaving unseen Chrome receipt intact!
        let consumed = barrierExecutor.consumeCompletedPreps(matching: peekedForSpec)
        XCTAssertEqual(consumed.map(\.bundleID), ["com.microsoft.teams2"])
        let remaining = barrierExecutor.peekCompletedPreps(forUtteranceID: "u_barrier")
        XCTAssertEqual(remaining.map(\.bundleID), ["com.google.Chrome"], "Speculative promotion must never swallow unseen late receipts")
    }

    func testFix4StrictEntityMatchingBlocksCrossProductAliasesCJKCompoundNamesAndGenericMail() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        // 1. Only WeChat is installed ("微信读书" is NOT installed): MUST hold and never falsely launch WeChat!
        let wxBook1 = dispatcher.evaluatePartial(.init(utteranceID: "u_wxbook", text: "打开微信读书然后查消息", timestampMonotonic: 100.0))
        let wxBook2 = dispatcher.evaluatePartial(.init(utteranceID: "u_wxbook", text: "打开微信读书然后查消息", timestampMonotonic: 100.4))
        XCTAssertEqual(wxBook1, .hold(reason: "unresolved_app_entity"), "CJK compound name '微信读书' must NOT falsely match '微信'")
        XCTAssertEqual(wxBook2, .hold(reason: "unresolved_app_entity"))

        // True WeChat + explicit connector still matches cleanly!
        let wx1 = dispatcher.evaluatePartial(.init(utteranceID: "u_wx", text: "打开微信然后给 Yulin 发消息", timestampMonotonic: 110.0))
        let wx2 = dispatcher.evaluatePartial(.init(utteranceID: "u_wx", text: "打开微信然后给 Yulin 发消息", timestampMonotonic: 110.4))
        XCTAssertEqual(wx1, .hold(reason: "awaiting_clause_stability"))
        if case .dispatchPrep(let wxTarget, _, _) = wx2 {
            XCTAssertEqual(wxTarget.bundleID, "com.tencent.xinWeChat")
        } else {
            XCTFail("Expected .dispatchPrep(WeChat) for '打开微信然后给 Yulin 发消息', got \(wx2)")
        }

        // 2. Distinct product variant "Microsoft Teams classic" must NOT cross-alias to teams2 when classic is absent.
        let classic1 = dispatcher.evaluatePartial(.init(utteranceID: "u_classic", text: "Open Microsoft Teams classic and check chat", timestampMonotonic: 120.0))
        let classic2 = dispatcher.evaluatePartial(.init(utteranceID: "u_classic", text: "Open Microsoft Teams classic and check chat", timestampMonotonic: 120.4))
        XCTAssertEqual(classic1, .hold(reason: "unresolved_app_entity"))
        XCTAssertEqual(classic2, .hold(reason: "unresolved_app_entity"))

        // 3. Generic Chinese "邮件" / "邮箱" must NOT unconditionally launch Apple Mail; explicit "Apple Mail" / "Mail" works.
        let genericMail = dispatcher.evaluatePartial(.init(utteranceID: "u_mail_zh", text: "打开邮件然后查一下昨天的回复", timestampMonotonic: 130.0))
        let genericInbox = dispatcher.evaluatePartial(.init(utteranceID: "u_inbox_zh", text: "打开邮箱然后查一下昨天的回复", timestampMonotonic: 131.0))
        XCTAssertEqual(genericMail, .hold(reason: "unresolved_app_entity"))
        XCTAssertEqual(genericInbox, .hold(reason: "unresolved_app_entity"))

        let explicitMail1 = dispatcher.evaluatePartial(.init(utteranceID: "u_mail_en", text: "Open Apple Mail and check inbox", timestampMonotonic: 132.0))
        let explicitMail2 = dispatcher.evaluatePartial(.init(utteranceID: "u_mail_en", text: "Open Apple Mail and check inbox", timestampMonotonic: 132.4))
        XCTAssertEqual(explicitMail1, .hold(reason: "awaiting_clause_stability"))
        if case .dispatchPrep(let mailTarget, _, _) = explicitMail2 {
            XCTAssertEqual(mailTarget.bundleID, "com.apple.mail")
        } else {
            XCTFail("Expected .dispatchPrep(Mail) for explicit 'Apple Mail', got \(explicitMail2)")
        }
    }

    func testFix5UncooperativeSlowSLMReturnsWithin110msAndEnforcesMaxConcurrentOne() async {
        final class UncooperativeSlowSLMScorer: JevSemanticScorer, @unchecked Sendable {
            private let lock = NSLock()
            private var inFlight = 0
            private(set) var peakInFlight = 0
            private(set) var totalInvocations = 0

            func disambiguate(_ context: JevSLMContext) async -> JevDecision? {
                lock.withLock {
                    inFlight += 1
                    totalInvocations += 1
                    if inFlight > peakInFlight { peakInFlight = inFlight }
                }
                // Deliberately uncooperative 300ms delay (ignores Swift Task cancellation completely!).
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.30) {
                        cont.resume()
                    }
                }
                lock.withLock { inFlight -= 1 }
                return .dispatchFull
            }
        }

        let scorer = UncooperativeSlowSLMScorer()
        let dispatcher = JevClauseDispatcher(
            catalog: Self.makeInstalledCatalog(),
            slmEnabled: true,
            slmTimeoutMs: 80.0,
            semanticScorer: scorer
        )

        // Single call must return deterministic fallback in < 110ms despite 300ms uncooperative SLM!
        let start = CFAbsoluteTimeGetCurrent()
        let decision = await dispatcher.evaluatePartialAsync(.init(
            utteranceID: "u_uncoop_1",
            text: "打开",
            timestampMonotonic: 100.0
        ))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertEqual(decision, .hold(reason: "awaiting_app_name"))
        XCTAssertLessThan(elapsedMs, 115.0, "Non-blocking 80ms timeout must NOT wait 300ms for uncooperative SLM (got \(elapsedMs)ms)")

        // While the first detached 300ms task is still running, 4 rapid follow-up calls must NOT pile up concurrency!
        await withTaskGroup(of: JevDecision.self) { group in
            for idx in 0..<4 {
                group.addTask {
                    await dispatcher.evaluatePartialAsync(.init(
                        utteranceID: "u_uncoop_burst_\(idx)",
                        text: "打开",
                        timestampMonotonic: 100.1 + Double(idx) * 0.01
                    ))
                }
            }
            for await d in group {
                XCTAssertEqual(d, .hold(reason: "awaiting_app_name"))
            }
        }
        XCTAssertEqual(scorer.peakInFlight, 1, "SLMConcurrencyGate must strictly enforce maxConcurrent == 1")
        XCTAssertEqual(dispatcher.peakSLMConcurrencyForTesting, 1)
        XCTAssertEqual(scorer.totalInvocations, 1, "Busy SLM gate must skip piling up new background SLM tasks")
    }

    @MainActor
    func testFix6CompoundBrakeAndSteerPreservesCorrectionAndCoalescedFinalSurvivesTurnCompletion() async throws {
        // Part A: Pure BRAKE_ONLY vs compound BRAKE_AND_STEER classification.
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("别发"),
            .brakeOnly(reason: "active_turn_brake")
        )
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )

        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let cfg = makeTestEnvConfig(extra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"])
        let recorder = JevResponsesStreamRecorder()
        let frame = try makeSolidFrame(displayID: 716)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "jev-fix6-test",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = JevControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 716) },
                postActionSleep: { _ in }
            ),
            jevDispatcher: JevClauseDispatcher(catalog: Self.makeInstalledCatalog(), steerCoalesceWindowMs: 650.0)
        )
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 300, frameCount: 15)

        // Start Turn 1 with an acted command so steering routes to `.steer`.
        session.dispatchEventForTesting(.userTranscript("Send the draft email", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "f6_t1")
        let t1Sent = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(t1Sent)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_f6_1\"}}\n\n")
        await h1.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 200,200:drafting\\n\"}\n\n")
        let acted1 = await waitUntil { !state.floatingLabels.isEmpty }
        XCTAssertTrue(acted1)

        // Compound brake+correction ("别发，改成明天下午再发"): MUST revoke old permit AND steer the correction!
        let oldPermit = session.executionPermit
        session.dispatchEventForTesting(.userTranscript("别发，改成明天下午再发", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "f6_compound")
        XCTAssertTrue(oldPermit.isRevoked, "Compound BRAKE_AND_STEER must immediately revoke old ExecutionPermit")

        let steerSent = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(steerSent, "Compound BRAKE_AND_STEER must preserve correction and send steering continuation")
        let steerBody = await recorder.rawBodyText(at: 1)
        XCTAssertTrue(steerBody.contains("改成明天下午再发"), "Steering payload must preserve the replacement instruction")

        // Part B: Admitted Final sitting in the 650ms STEER_COALESCE buffer MUST survive natural turn completion!
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_f6_2\"}}\n\n")
        await h2.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 220,220:updated\\n\"}\n\n")
        let acted2 = await waitUntil { state.floatingLabels.contains(where: { $0.text == "updated" }) }
        XCTAssertTrue(acted2)

        // Buffer an incomplete admitted Final inside STEER_COALESCE (650ms window).
        session.dispatchEventForTesting(.userTranscript("然后帮我", isFinal: true, utteranceMetrics: nearField), telemetryUtteranceID: "f6_buffered")
        XCTAssertTrue(session.isSteerCoalesceTimerArmedForTesting)

        // Active turn finishes naturally BEFORE the 650ms timer fires!
        await h2.yieldSSE("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n")
        await h2.yieldSSE("event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_f6_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10}}}\n\n")
        await h2.finish()

        // The admitted Final MUST be handed off cleanly as Request #3 instead of being silently dropped!
        let handoffSent = await waitUntil(timeoutSeconds: 2.0) { await recorder.requestCount() == 3 }
        XCTAssertTrue(handoffSent, "Admitted Final in STEER_COALESCE buffer must survive natural turn completion")
        let handoffBody = await recorder.rawBodyText(at: 2)
        XCTAssertTrue(handoffBody.contains("然后帮我"), "Handoff request must contain the preserved admitted Final")
    }

    func testFix7AcousticEOSLeadNotInflatedByCommitLagAndObjectNounCancelRemainsTailAppend() {
        // 1. Acoustic EOS lead (lastVoicedFrameAt) vs Commit lead (smartTurnCommitAt):
        // Speech starts at 100.0, actionable clause at 100.6, last voiced frame at 102.0 (acoustic lead = 1400ms),
        // Smart-Turn commits 450ms later at 102.45 (commit lead = 1850ms).
        let snapshot = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 102.0,
            smartTurnCommitAt: 102.45,
            firstStablePartialAt: nil,
            firstStablePartial: nil,
            stoppedLatestPartial: "打开 Teams 然后给 Yulin 发消息",
            stablePartialRevised: false,
            speechStartedAt: 100.0,
            firstPartialAt: 100.2,
            partialRevisionCount: 4,
            firstActionableClauseAt: 100.6,
            clausePrefixCandidate: "打开 Teams"
        )
        let eval = PartialASRShadowEvaluator.evaluateClauseTimeline(
            snapshot: snapshot,
            finalTranscript: "打开 Teams 然后给 Yulin 发消息",
            finalReceivedAt: 102.65
        )
        XCTAssertEqual(eval.firstActionablePrefixBeforeAcousticEOSMs ?? -1, 1400.0, accuracy: 0.1, "Acoustic EOS lead must be measured against lastVoicedFrameAt")
        XCTAssertEqual(eval.firstActionablePrefixBeforeCommitMs ?? -1, 1850.0, accuracy: 0.1, "Commit lead must be reported separately against smartTurnCommitAt")
        XCTAssertEqual(eval.firstActionablePrefixBeforeEOSMs ?? -1, 1400.0, accuracy: 0.1, "Summary EOS lead must NOT be inflated by 450ms commit lag")
        XCTAssertEqual(eval.utteranceDurationMs ?? -1, 2000.0, accuracy: 0.1)

        // 2. Object noun phrase containing "取消" / "cancel" MUST remain `.tailAppend`, NOT contradiction!
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 然后搜索取消订单流程"
            ),
            .tailAppend,
            "Object noun phrase '搜索取消订单流程' must still classify as tail_append"
        )
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "Open Teams",
                final: "Open Teams and search how to cancel subscription"
            ),
            .tailAppend,
            "Object noun phrase 'how to cancel subscription' must still classify as tail_append"
        )
        // Standalone / clause-level cancellation MUST still classify as `.lexicalRewrite`.
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 然后取消吧"
            ),
            .lexicalRewrite
        )
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "Open Teams",
                final: "Open Teams cancel that"
            ),
            .lexicalRewrite
        )
    }

    // MARK: - 13. Round-2 Surgical Fixes Negative Controls

    func testRound2PrepResetDuringFirstAwaitOrFrontmostCheckNeverCallsLauncherOrPollutesNewGeneration() async {
        let clock = JevFakeClock(start: 900.0)
        let teams = LocalPrepAppTarget(
            canonicalName: "Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            appURL: URL(fileURLWithPath: "/Applications/Microsoft Teams.app"),
            matchedAlias: "teams"
        )

        // Case A: `resetAll()` occurs during `frontmostBundleIDProvider()` -> MUST NOT call launcher or write receipt!
        let launchesA = JevLaunchRecorder()
        final class ExecutorBox: @unchecked Sendable {
            private let lock = NSLock()
            var ref: LocalAppPrepExecutor?
            func set(_ e: LocalAppPrepExecutor) { lock.withLock { ref = e } }
            func get() -> LocalAppPrepExecutor? { lock.withLock { ref } }
        }
        let boxA = ExecutorBox()
        let executorA = LocalAppPrepExecutor(
            launcher: { target in launchesA.record(target) },
            frontmostBundleIDProvider: {
                // Simulate concurrent `resetAll()` firing right during frontmost lookup!
                boxA.get()?.resetAll()
                return "com.apple.finder"
            },
            monotonicNowProvider: { clock.now }
        )
        boxA.set(executorA)
        let outcomeA = await executorA.executePrep(
            target: teams,
            utteranceID: "u_r2_front_reset",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext()
        )
        XCTAssertEqual(outcomeA, .blocked(reason: "utterance_cancelled_or_reset"))
        XCTAssertEqual(launchesA.count, 0, "resetAll() during frontmostBundleIDProvider must NEVER invoke launcher")
        XCTAssertTrue(executorA.peekCompletedPreps(forUtteranceID: "u_r2_front_reset").isEmpty)

        // Case B: `resetAll()` occurs during the FIRST `await safetyProvider()` -> MUST NOT reserve or call launcher!
        let launchesB = JevLaunchRecorder()
        let boxB = ExecutorBox()
        let executorB = LocalAppPrepExecutor(
            launcher: { target in launchesB.record(target) },
            frontmostBundleIDProvider: { "com.apple.finder" },
            monotonicNowProvider: { clock.now }
        )
        boxB.set(executorB)
        let outcomeB = await executorB.executePrep(
            target: teams,
            utteranceID: "u_r2_first_await_reset",
            clauseText: "打开 Teams",
            safetyProvider: {
                boxB.get()?.resetAll()
                return PrepSafetyContext()
            }
        )
        XCTAssertEqual(outcomeB, .blocked(reason: "utterance_cancelled_or_reset"))
        XCTAssertEqual(launchesB.count, 0, "resetAll() during first safetyProvider await must NEVER invoke launcher")

        // Verify the new generation accepts a fresh utterance with the same ID cleanly (zero stale reservation).
        let freshAfterReset = await executorB.executePrep(
            target: teams,
            utteranceID: "u_r2_first_await_reset",
            clauseText: "打开 Teams",
            safety: PrepSafetyContext()
        )
        if case .executed = freshAfterReset {
            XCTAssertEqual(launchesB.count, 1)
        } else {
            XCTFail("Fresh post-reset generation must not be poisoned by stale pre-reset reservation, got \(freshAfterReset)")
        }

        // Case C: Task cancellation during `frontmostBundleIDProvider()` -> MUST NOT call launcher!
        let launchesC = JevLaunchRecorder()
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            var task: Task<PrepExecutionOutcome, Never>?
            var readyCont: CheckedContinuation<Void, Never>?
            func setAndSignal(_ t: Task<PrepExecutionOutcome, Never>) {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    task = t
                    let c = readyCont
                    readyCont = nil
                    return c
                }
                cont?.resume()
            }
            func waitUntilReady() async {
                await withCheckedContinuation { cont in
                    let alreadyReady: Bool = lock.withLock {
                        if task != nil { return true }
                        readyCont = cont
                        return false
                    }
                    if alreadyReady { cont.resume() }
                }
            }
            func cancel() { lock.withLock { task?.cancel() } }
        }
        let taskBox = TaskBox()
        let executorC = LocalAppPrepExecutor(
            launcher: { target in launchesC.record(target) },
            frontmostBundleIDProvider: {
                taskBox.cancel()
                return "com.apple.finder"
            },
            monotonicNowProvider: { clock.now }
        )
        let taskC = Task<PrepExecutionOutcome, Never> {
            await taskBox.waitUntilReady()
            return await executorC.executePrep(
                target: teams,
                utteranceID: "u_r2_front_cancel",
                clauseText: "打开 Teams",
                safety: PrepSafetyContext()
            )
        }
        taskBox.setAndSignal(taskC)
        let outcomeC = await taskC.value
        XCTAssertEqual(outcomeC, .blocked(reason: "task_cancelled"))
        XCTAssertEqual(launchesC.count, 0, "Cancellation during frontmostBundleIDProvider must NEVER invoke launcher")
    }

    func testRound2ASCIIToCJKVariantQualifierAndPoliteCompoundBrakeAndSteer() {
        let dispatcher = JevClauseDispatcher(catalog: Self.makeInstalledCatalog())

        // 1. ASCII-to-CJK boundary on uninstalled product variant ("打开 Microsoft Teams classic然后查消息") MUST hold!
        let classicCN1 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_r2_classic_cn",
            text: "打开 Microsoft Teams classic然后查消息",
            timestampMonotonic: 200.0
        ))
        let classicCN2 = dispatcher.evaluatePartial(.init(
            utteranceID: "u_r2_classic_cn",
            text: "打开 Microsoft Teams classic然后查消息",
            timestampMonotonic: 200.4
        ))
        XCTAssertEqual(classicCN1, .hold(reason: "unresolved_app_entity"), "ASCII-to-CJK 'classic然后查消息' must NOT fall back to new Teams")
        XCTAssertEqual(classicCN2, .hold(reason: "unresolved_app_entity"))

        // 2. Polite leading prefixes before compound brake+correction MUST return `.brakeAndSteer` (preserving correction)!
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("请别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("麻烦别发，改给玉林"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改给玉林")
        )
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("先别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )
        XCTAssertEqual(
            JevClauseDispatcher.classifyBrakeIntent("please don't send, change it to tomorrow"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "change it to tomorrow")
        )
        // Polite leading prefix on a normal non-brake command remains `.none`.
        XCTAssertEqual(JevClauseDispatcher.classifyBrakeIntent("先打开 Chrome 然后查天气"), .none)
    }
}
