import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Private Deterministic Test Fixtures

private final class HardeningClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 500.0) {
        self.current = start
    }

    var now: TimeInterval {
        lock.withLock { current }
    }

    func advance(ms: Double) {
        lock.withLock { current += ms / 1000.0 }
    }
}

private final class HardeningTurnPredictor: AcousticTurnPredictor, @unchecked Sendable {
    let name = "hardening_stub_smart_turn"
    private let lock = NSLock()
    private var responses: [Double]
    private let fallback: Double
    private let inferenceMs: Double

    init(responses: [Double] = [], fallback: Double = 0.10, inferenceMs: Double = 5.0) {
        self.responses = responses
        self.fallback = fallback
        self.inferenceMs = inferenceMs
    }

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        predictEndOfTurnWithTiming(pcm24kMono: pcm24kMono)?.probability
    }

    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        lock.withLock {
            let prob = responses.isEmpty ? fallback : responses.removeFirst()
            return AcousticTurnPrediction(probability: prob, inferenceMs: inferenceMs)
        }
    }
}

private final class HardeningEventCollector: @unchecked Sendable {
    struct Entry: Sendable {
        let event: AzureTranscriptionEvent
        let telemetryUtteranceID: String?
    }

    private let lock = NSLock()
    private var _entries: [Entry] = []
    private var _outboundPayloads: [[String: Any]] = []

    func recordEvent(_ event: AzureTranscriptionEvent, telemetryUtteranceID: String?) {
        lock.withLock {
            _entries.append(Entry(event: event, telemetryUtteranceID: telemetryUtteranceID))
        }
    }

    func recordOutboundJSON(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        lock.withLock {
            _outboundPayloads.append(obj)
        }
    }

    var entries: [Entry] {
        lock.withLock { _entries }
    }

    var outboundPayloads: [[String: Any]] {
        lock.withLock { _outboundPayloads }
    }

    func resetOutbound() {
        lock.withLock { _outboundPayloads.removeAll() }
    }
}

private actor MockDirtyTranscriptionTransport: AzureTranscriptionTransport {
    private var handler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
    private var isConnectedState = false

    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        self.handler = { event, _ in handler(event) }
    }

    func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {
        isConnectedState = true
        handler?(.connected(model: "mock-asr"), nil)
    }

    func disconnect() async {
        isConnectedState = false
    }

    func connected() async -> Bool { isConnectedState }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func commitAudioBuffer() async throws {}
    func clearAudioBuffer() async throws {}

    func emit(_ event: AzureTranscriptionEvent, telemetryUtteranceID: String? = nil) {
        handler?(event, telemetryUtteranceID)
    }
}

private final class RealtimeEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RealtimeEvent] = []

    func append(_ event: RealtimeEvent) {
        lock.withLock { storage.append(event) }
    }

    var events: [RealtimeEvent] {
        lock.withLock { storage }
    }
}

// MARK: - Audio / ASR Hardening Tests (#117, #132, #107)

final class AudioASRHardeningTests: XCTestCase {

    // MARK: - Shared Helpers

    /// Generates a deterministic mono 24 kHz PCM16 sine wave calibrated to `targetRMS`.
    private static func makePCM16(durationMs: Int = 40, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 320.0 * Double(i) / Double(sampleRate)
            let value = peakAmplitude * sin(phase)
            let sample = Int16(clamping: Int((value * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static let noiseFloor40ms = makePCM16(durationMs: 40, targetRMS: 0.002)
    private static let farField40ms = makePCM16(durationMs: 40, targetRMS: 0.008)
    private static let nearFieldSpeech40ms = makePCM16(durationMs: 40, targetRMS: 0.060)

    private func makeTelemetryLogger() throws -> (logger: TelemetryLogger, eventsURL: URL, cleanup: () -> Void) {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-asr-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let envCfg = EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"])
        let logger = TelemetryLogger(
            config: envCfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        return (logger, eventsURL, { try? FileManager.default.removeItem(at: tmpDir) })
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return content
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
    }

    private func readRawTelemetryLines(at url: URL) throws -> [String] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return content.split(separator: "\n").map(String.init)
    }

    /// Computes exact PCM16 audio bytes appended before each `input_audio_buffer.commit`
    /// in a captured outbound payload sequence (resetting on `commit`, `clear`, and `session.update`).
    private func audioBytesPrecedingEachCommit(in payloads: [[String: Any]]) -> [Int] {
        var bytesSinceReset = 0
        var results: [Int] = []
        for payload in payloads {
            guard let type = payload["type"] as? String else { continue }
            switch type {
            case "session.update", "input_audio_buffer.clear":
                bytesSinceReset = 0
            case "input_audio_buffer.append":
                if let b64 = payload["audio"] as? String, let decoded = Data(base64Encoded: b64) {
                    bytesSinceReset += decoded.count
                }
            case "input_audio_buffer.commit":
                results.append(bytesSinceReset)
                bytesSinceReset = 0
            default:
                break
            }
        }
        return results
    }

    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        pollIntervalNs: UInt64 = 5_000_000,
        condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return condition()
    }

    // MARK: - Issue #117: Dormant Wake Reconnect Audio-Commit Pairing

    func testIssue117SlowDormantWakeEvictsOldestUtteranceAtomicallyWithoutEmptyCommit() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let clock = HardeningClock(start: 100.0)
        let collector = HardeningEventCollector()
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            speechStartThreshold: 0.018,
            speechStopThreshold: 0.010,
            silenceDurationMs: 600,
            minSpeechMs: 120,
            preRollChunks: 5,
            minOnsetFrames: 2,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                maxBufferedChunks: 120,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        // Initial connection -> transition to `.dormant`.
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_117_init"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_117_init","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"900s idle timeout"}}"#)
        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)
        collector.resetOutbound()

        // Roll realistic room noise floor (0.002 RMS) while dormant.
        for _ in 0..<5 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }

        // Utterance 1 (u1): 400ms valid near-field speech (10 frames) + 600ms silence (15 frames) -> wakes WS and queues `.commit(u1)`.
        for _ in 0..<10 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.nearFieldSpeech40ms)
        }
        let wakingState = await client.currentHandshakeState()
        XCTAssertEqual(wakingState, .awaitingSessionCreated)
        for _ in 0..<15 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }

        // Reconnect is STILL in flight (> 4.8s slow wake): Utterance 2 (u2) speaks 4.0s (100 frames) + 600ms silence (15 frames).
        // Total queued chunks without eviction = 30 (u1) + 115 (u2) = 145 > 120 maxBufferedChunks.
        for _ in 0..<100 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.nearFieldSpeech40ms)
        }
        for _ in 0..<15 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }

        let bufferedBeforeReady = await client.bufferedChunkCount()
        XCTAssertLessThanOrEqual(bufferedBeforeReady, 120)

        // Slow reconnect finally completes after ~5.8s.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_117_wake"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_117_wake","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        let commitByteCounts = audioBytesPrecedingEachCommit(in: collector.outboundPayloads)
        XCTAssertEqual(commitByteCounts.count, 1, "Evicted u1 must NEVER transmit an orphaned 0ms commit; only u2 should commit")
        let u2AudioBytes = try XCTUnwrap(commitByteCounts.first)
        XCTAssertGreaterThanOrEqual(u2AudioBytes, 4800, "Every transmitted commit must carry >= 100ms (4800 bytes) of PCM16 audio")
        XCTAssertEqual(u2AudioBytes, 115 * Self.nearFieldSpeech40ms.count, "u2 must preserve all 115 intact audio chunks (4.6s)")

        // u1 must have received a clean `.speechDiscarded(.disconnected)` lifecycle termination.
        let startedUIDs = collector.entries.compactMap { entry -> String? in
            if case .speechStarted = entry.event { return entry.telemetryUtteranceID }
            return nil
        }
        XCTAssertEqual(startedUIDs.count, 2)
        let u1UID = startedUIDs[0]
        let u2UID = startedUIDs[1]
        let discardedForU1 = collector.entries.contains { entry in
            if case .speechDiscarded(.disconnected) = entry.event {
                return entry.telemetryUtteranceID == u1UID
            }
            return false
        }
        XCTAssertTrue(discardedForU1, "Evicted u1 must emit .speechDiscarded(.disconnected)")

        // Server processes u2 cleanly with zero `input_audio_buffer_commit_empty`.
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u2"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u2","transcript":"打开日历"}"#)

        let completedEntries = collector.entries.compactMap { entry -> (String, String?)? in
            if case .completed(_, let transcript, _) = entry.event {
                return (transcript, entry.telemetryUtteranceID)
            }
            return nil
        }
        XCTAssertEqual(completedEntries.count, 1)
        XCTAssertEqual(completedEntries.first?.0, "打开日历")
        XCTAssertEqual(completedEntries.first?.1, u2UID)

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let evictions = records.filter { ($0["name"] as? String) == "voice.asr_pending_utterance_evicted" }
        XCTAssertEqual(evictions.count, 1)
        XCTAssertEqual(evictions.first?["utterance_id"] as? String, u1UID)
        XCTAssertEqual(evictions.first?["dropped_chunks"] as? Int, 30)
    }

    func testIssue117SlowDormantWakeEvictsFinalizedTentativeChainCleanly() async throws {
        let clock = HardeningClock(start: 200.0)
        let collector = HardeningEventCollector()
        // u1: 10 holds (400..1120ms) -> 800ms tentative commit + 1200ms promotion while still reconnecting.
        // u2: commits cleanly at 400ms@0.95 after overflowing maxBufferedChunks = 40 (1.6s).
        let predictor = HardeningTurnPredictor(
            responses: [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.95],
            fallback: 0.95,
            inferenceMs: 5.0
        )
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                maxBufferedChunks: 40,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_chain_0"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_chain_0","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"idle"}}"#)
        collector.resetOutbound()

        // u1 while waking: 4 speech + 30 silence (800ms tentative commit, 1200ms promoted while still handshaking!).
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<30 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        // u2 while STILL waking: 24 speech + 10 silence -> pushes total > 40 chunks, evicting finalized u1 chain atomically!
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        let chainStillActive = await client.hasActiveContinuationStateForTesting()
        XCTAssertFalse(chainStillActive, "Evicted tentative chain for u1 must be removed from continuationChains")

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_chain_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_chain_1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        let commitByteCounts = audioBytesPrecedingEachCommit(in: collector.outboundPayloads)
        XCTAssertEqual(commitByteCounts.count, 1, "Only u2 should commit after u1's tentative chain was evicted")
        XCTAssertGreaterThanOrEqual(commitByteCounts[0], 4800)

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_u2_chain"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_u2_chain","transcript":"继续执行"}"#)

        let finals = collector.entries.compactMap { entry -> String? in
            if case .completed(_, let t, _) = entry.event { return t }
            return nil
        }
        XCTAssertEqual(finals, ["继续执行"])
    }

    func testIssue117ThreeUtterancesEvictOldestAndPreserveRemainingTwoInFIFOOrder() async throws {
        let clock = HardeningClock(start: 300.0)
        let collector = HardeningEventCollector()
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            speechStartThreshold: 0.018,
            speechStopThreshold: 0.010,
            silenceDurationMs: 200,
            minSpeechMs: 120,
            preRollChunks: 2,
            minOnsetFrames: 2,
            minUtterancePeakRMS: 0.015
        )
        // Each utterance = 2 preRoll + 4 speech + 5 silence = 11 chunks (440ms).
        // maxBufferedChunks = 24 fits 2 utterances (22 chunks) and evicts u1 when u3 pushes past 24!
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                maxBufferedChunks: 24,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_fifo_0"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_fifo_0","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"idle"}}"#)
        collector.resetOutbound()

        for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        for _ in 0..<3 {
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
            for _ in 0..<5 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
            for _ in 0..<2 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        }

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_fifo_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_fifo_1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        let commitByteCounts = audioBytesPrecedingEachCommit(in: collector.outboundPayloads)
        XCTAssertEqual(commitByteCounts.count, 2, "u1 evicted atomically; u2 and u3 must both flush cleanly")
        XCTAssertTrue(commitByteCounts.allSatisfy { $0 >= 4800 }, "Neither u2 nor u3 may emit an empty or <100ms commit")
    }

    func testIssue117FlushDropsUnderMinimumQueuedCommitAndClearsResidualBytes() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let clock = HardeningClock(start: 400.0)
        let collector = HardeningEventCollector()
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            speechStartThreshold: 0.018,
            speechStopThreshold: 0.010,
            silenceDurationMs: 200,
            minSpeechMs: 120,
            preRollChunks: 0,
            minOnsetFrames: 2,
            minUtterancePeakRMS: 0.015
        )
        // maxBufferedChunks = 2 (80ms = 3840 bytes < 4800 bytes Azure 100ms minimum).
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                maxBufferedChunks: 2,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_min_0"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_min_0","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"idle"}}"#)
        collector.resetOutbound()

        // Single utterance while dormant-waking: only last 2 chunks (80ms = 3840 bytes) fit in pendingActions before `.commit`.
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<5 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_min_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_min_1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        let types = collector.outboundPayloads.compactMap { $0["type"] as? String }
        XCTAssertFalse(types.contains("input_audio_buffer.commit"), "Must never transmit a <100ms queued commit")
        XCTAssertTrue(types.contains("input_audio_buffer.clear"), "Residual <100ms bytes must be cleared from server buffer")
        XCTAssertTrue(collector.entries.contains {
            if case .speechDiscarded(.disconnected) = $0.event { return true }
            return false
        })

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let dropped = records.filter { ($0["name"] as? String) == "voice.asr_pending_commit_dropped_empty" }
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?["buffered_bytes"] as? Int, 3840)
        XCTAssertEqual(dropped.first?["min_commit_bytes"] as? Int, 4800)
    }

    // MARK: - Issue #132: Preserve Original Speech-End Baseline Across Discarded Continuation Noise Bursts

    func testIssue132TentativePromotionAfterDiscardedNoiseBurstPreservesOriginalSpeechEndLatency() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let clock = HardeningClock(start: 1000.0)
        let collector = HardeningEventCollector()
        let predictor = HardeningTurnPredictor(responses: [], fallback: 0.10, inferenceMs: 6.0)
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_132"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_132","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // 1. User speaks 160ms near-field (4 frames): last voiced frame at t = 1000.160.
        for _ in 0..<4 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.nearFieldSpeech40ms)
        }
        // 2. 960ms silence (24 frames): 800ms tentative commit fires at t = 1000.960; pause reaches 960ms at t = 1001.120.
        for _ in 0..<24 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_132_seg1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_132_seg1","transcript":"帮我打开终端"}"#)

        // 3. Brief 40ms noise burst (< minSpeechMs) at t = 1001.160, followed by 600ms silence (15 frames) -> promotion at t = 1001.760.
        clock.advance(ms: 40)
        await client.appendAudioPCM16(Self.nearFieldSpeech40ms)
        for _ in 0..<15 {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }

        // True elapsed speech-end -> promotion = 960ms + 40ms + 600ms = 1600.0ms (NOT reset 600.0ms!).
        let stoppedEventLatency = collector.entries.compactMap { entry -> Double? in
            if case .speechStopped(let latencyMs, _) = entry.event { return latencyMs }
            return nil
        }.first
        XCTAssertEqual(try XCTUnwrap(stoppedEventLatency), 1600.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(client.consumeLastEndpointLatencyMs()), 1600.0, accuracy: 0.5)

        let finals = collector.entries.compactMap { entry -> String? in
            if case .completed(_, let t, _) = entry.event { return t }
            return nil
        }
        XCTAssertEqual(finals, ["帮我打开终端"], "Original utterance Final must still deliver cleanly")

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let shortDiscards = records.filter { ($0["name"] as? String) == "vad.short_burst_discarded" }
        XCTAssertEqual(shortDiscards.count, 1)
        XCTAssertEqual(shortDiscards.first?["reason"] as? String, "continuation_noise_cleared")

        let promoted = records.filter { ($0["name"] as? String) == "smart_turn.tentative_promoted" }
        XCTAssertEqual(promoted.count, 1)
        let promo = try XCTUnwrap(promoted.first)
        XCTAssertEqual(promo["promotion_reason"] as? String, "continuation_noise_cleared")
        XCTAssertEqual(promo["endpoint_latency_ms"] as? Double ?? -1, 1600.0, accuracy: 0.5)
        XCTAssertEqual(promo["trailing_silence_ms"] as? Double ?? -1, 1600.0, accuracy: 0.5)
        XCTAssertEqual(promo["continuation_noise_wait_ms"] as? Double ?? -1, 600.0, accuracy: 0.5)
        XCTAssertEqual(promo["saved_wait_ms"] as? Double ?? -1, 800.0, accuracy: 0.5)
    }

    func testIssue132MultiHopValidContinuationUpdatesBaselineThenNoiseBurstPreservesHop2SpeechEnd() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let clock = HardeningClock(start: 2000.0)
        let collector = HardeningEventCollector()
        let predictor = HardeningTurnPredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_132_hop"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_132_hop","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Hop 1: 160ms speech -> 960ms pause (800ms tentative #1).
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"hop_1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"hop_1","transcript":"帮我查一下"}"#)

        // Hop 2 (valid continuation): 160ms real speech -> 880ms silence (22 frames; 800ms tentative #2 updates baseline!).
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<22 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"hop_2"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"hop_2","transcript":"今天的天气"}"#)

        // 40ms noise burst after Hop 2 + 600ms silence -> promotion latency MUST be 880 + 40 + 600 = 1520.0ms!
        clock.advance(ms: 40)
        await client.appendAudioPCM16(Self.nearFieldSpeech40ms)
        for _ in 0..<15 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let promo = try XCTUnwrap(records.first { ($0["name"] as? String) == "smart_turn.tentative_promoted" })
        XCTAssertEqual(promo["promotion_reason"] as? String, "continuation_noise_cleared")
        XCTAssertEqual(promo["endpoint_latency_ms"] as? Double ?? -1, 1520.0, accuracy: 0.5)
        XCTAssertEqual(promo["continuation_noise_wait_ms"] as? Double ?? -1, 600.0, accuracy: 0.5)

        let finals = collector.entries.compactMap { entry -> String? in
            if case .completed(_, let t, _) = entry.event { return t }
            return nil
        }
        XCTAssertEqual(finals, ["帮我查一下今天的天气"])
    }

    func testIssue132FarFieldNoiseBurstAfterTentativeCommitPreservesOriginalSpeechEndLatency() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let clock = HardeningClock(start: 3000.0)
        let collector = HardeningEventCollector()
        // 6 holds across 400..800ms (840ms pause) for seg 1, then 0.95 at standard 480ms probe for far-field seg 2 -> far_field_rejected!
        let predictor = HardeningTurnPredictor(
            responses: [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.95],
            fallback: 0.95,
            inferenceMs: 5.0
        )
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = HybridVoiceActivityDetector.Configuration(
            speechStartThreshold: 0.018,
            speechStopThreshold: 0.006, // allows 0.008 far-field frame to continue while speaking, then fail minUtterancePeakRMS (0.015)
            silenceDurationMs: 600,
            minSpeechMs: 120,
            preRollChunks: 5,
            minOnsetFrames: 2,
            minUtterancePeakRMS: 0.015
        )
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_132_ff"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_132_ff","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Seg 1: 160ms near-field speech -> 840ms pause (21 silence frames; tentative commit at 800ms).
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.nearFieldSpeech40ms) }
        for _ in 0..<21 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"ff_seg1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"ff_seg1","transcript":"关闭窗口"}"#)

        // Far-field coworker cough: 120ms (3 frames at 0.008 RMS < 0.015 minUtterancePeakRMS) + 480ms silence (12 frames) -> far_field_rejected!
        for _ in 0..<3 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.farField40ms) }
        for _ in 0..<12 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let farFieldDiscards = records.filter { ($0["name"] as? String) == "vad.far_field_rejected" }
        XCTAssertEqual(farFieldDiscards.count, 1)
        XCTAssertEqual(farFieldDiscards.first?["reason"] as? String, "continuation_noise_cleared")

        let promo = try XCTUnwrap(records.first { ($0["name"] as? String) == "smart_turn.tentative_promoted" })
        // True elapsed = 840ms + 120ms + 480ms = 1440.0ms (NOT 485.0ms from the rejected far-field burst!).
        XCTAssertEqual(promo["promotion_reason"] as? String, "continuation_noise_cleared")
        XCTAssertEqual(promo["endpoint_latency_ms"] as? Double ?? -1, 1440.0, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(promo["endpoint_latency_ms"] as? Double ?? 0, 1400.0)
    }

    func testIssue132HybridVADPreservedTentativeEndpointLatencyMsDirect() {
        let predictor = HardeningTurnPredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let vad = HybridVoiceActivityDetector(
            configuration: .default,
            predictor: predictor,
            speechDetector: nil
        )

        // Normal short burst without tentative commit: preservedTentativeEndpointLatencyMs must be nil.
        for _ in 0..<2 { _ = vad.process(Self.nearFieldSpeech40ms) } // 80ms < 120ms minSpeechMs
        var normalDiscardDecision: HybridVoiceActivityDetector.Decision?
        for _ in 0..<15 {
            let d = vad.process(Self.noiseFloor40ms)
            if d.shouldClearBuffer { normalDiscardDecision = d }
        }
        XCTAssertNotNil(normalDiscardDecision)
        XCTAssertNil(normalDiscardDecision?.preservedTentativeEndpointLatencyMs)

        // 800ms tentative commit -> 160ms more silence (960ms total) -> 40ms noise -> 600ms silence -> 1600ms preserved!
        for _ in 0..<4 { _ = vad.process(Self.nearFieldSpeech40ms) }
        var sawTentative = false
        for _ in 0..<24 {
            let d = vad.process(Self.noiseFloor40ms)
            if d.shouldTentativeCommit { sawTentative = true }
        }
        XCTAssertTrue(sawTentative)

        let resumeDecision = vad.process(Self.nearFieldSpeech40ms)
        XCTAssertTrue(resumeDecision.didContinueAfterTentativeCommit)
        XCTAssertEqual(resumeDecision.tentativeResumePauseMs ?? -1, 960.0, accuracy: 0.1)

        var noiseClearDecision: HybridVoiceActivityDetector.Decision?
        for _ in 0..<15 {
            let d = vad.process(Self.noiseFloor40ms)
            if d.shouldClearBuffer { noiseClearDecision = d }
        }
        XCTAssertNotNil(noiseClearDecision)
        XCTAssertEqual(noiseClearDecision?.endpointLatencyMs ?? -1, 600.0, accuracy: 0.1)
        XCTAssertEqual(noiseClearDecision?.preservedTentativeEndpointLatencyMs ?? -1, 1600.0, accuracy: 0.1)
    }

    // MARK: - Issue #107: Sanitize U+FFFD Replacement Characters in ASR Transcripts

    func testIssue107SanitizeTranscriptReplacementCharsHelperEdgeCases() {
        // 1. Exact Issue #107 real-machine evidence string.
        let evidence = "好的， \u{FFFD}SkyDev Copilot 你有刚才听到我现在对我角色的定位以及我想达到的目标是什么吗？"
        let r1 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(evidence)
        XCTAssertEqual(r1.sanitized, "好的， SkyDev Copilot 你有刚才听到我现在对我角色的定位以及我想达到的目标是什么吗？")
        XCTAssertEqual(r1.replacementCount, 1)

        // 2. Space on both sides of U+FFFD collapses doubled horizontal space cleanly.
        let r2 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars("open \u{FFFD} Safari")
        XCTAssertEqual(r2.sanitized, "open Safari")
        XCTAssertEqual(r2.replacementCount, 1)

        let r3 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars("hello \u{FFFD}\u{FFFD}  world")
        XCTAssertEqual(r3.sanitized, "hello world")
        XCTAssertEqual(r3.replacementCount, 2)

        // 3. Streaming partial leading space preserved while collapsing duplicates created by removal.
        let r4 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(" \u{FFFD}safari")
        XCTAssertEqual(r4.sanitized, " safari")
        XCTAssertEqual(r4.replacementCount, 1)

        let r5 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(" \u{FFFD} safari")
        XCTAssertEqual(r5.sanitized, " safari")
        XCTAssertEqual(r5.replacementCount, 1)

        // 4. Intentional line breaks and untouched regions preserved.
        let r6 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars("第一行\n\n第二行 \u{FFFD} 结束")
        XCTAssertEqual(r6.sanitized, "第一行\n\n第二行 结束")
        XCTAssertEqual(r6.replacementCount, 1)

        // 5. Fast-path returns clean text byte-for-byte untouched.
        let r7 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars("clean  text\nline2")
        XCTAssertEqual(r7.sanitized, "clean  text\nline2")
        XCTAssertEqual(r7.replacementCount, 0)

        // 6. Pure U+FFFD collapses to empty string.
        let r8 = AzureTranscriptionClient.sanitizeTranscriptReplacementChars("\u{FFFD}\u{FFFD}")
        XCTAssertEqual(r8.sanitized, "")
        XCTAssertEqual(r8.replacementCount, 2)
    }

    func testIssue107AzureTranscriptionClientSanitizesPartialsAndFinalsWithPrivacySafeTelemetry() async throws {
        let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
        defer { cleanup() }

        let collector = HardeningEventCollector()
        let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: envCfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { collector.recordOutboundJSON($0) },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid)
        }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_107"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_107","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Delta, intermediate, and completed frames containing U+FFFD.
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_107","delta":"好的， \uFFFD"}"#
        )
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_107","intermediate":" \uFFFD SkyDev"}"#
        )
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_107","transcript":"好的， \uFFFDSkyDev Copilot \uFFFD 你有刚才听到吗？"}"#
        )
        // Pure U+FFFD final becomes empty string "" so downstream clears transcribing HUD cleanly.
        await client.handleServerEventJSON(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_107_empty","transcript":"\uFFFD\uFFFD"}"#
        )

        let deltas = collector.entries.compactMap { entry -> String? in
            if case .delta(let text, _, _) = entry.event { return text }
            return nil
        }
        let intermediates = collector.entries.compactMap { entry -> String? in
            if case .intermediateHypothesis(let text, _, _) = entry.event { return text }
            return nil
        }
        let finals = collector.entries.compactMap { entry -> String? in
            if case .completed(_, let text, _) = entry.event { return text }
            return nil
        }

        XCTAssertEqual(deltas, ["好的， "])
        XCTAssertEqual(intermediates, [" SkyDev"])
        XCTAssertEqual(finals, ["好的， SkyDev Copilot 你有刚才听到吗？", ""])
        XCTAssertTrue(finals.allSatisfy { !$0.unicodeScalars.contains("\u{FFFD}") })

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let sanitizedEvents = records.filter { ($0["name"] as? String) == "voice.asr_fffd_sanitized" }
        XCTAssertEqual(sanitizedEvents.count, 4)

        XCTAssertEqual(sanitizedEvents[0]["stage"] as? String, "delta")
        XCTAssertEqual(sanitizedEvents[0]["count"] as? Int, 1)
        XCTAssertEqual(sanitizedEvents[1]["stage"] as? String, "intermediate")
        XCTAssertEqual(sanitizedEvents[1]["count"] as? Int, 1)
        XCTAssertEqual(sanitizedEvents[2]["stage"] as? String, "completed")
        XCTAssertEqual(sanitizedEvents[2]["count"] as? Int, 2)
        XCTAssertEqual(sanitizedEvents[2]["replacement_char_count"] as? Int, 2)
        XCTAssertEqual(sanitizedEvents[3]["stage"] as? String, "completed")
        XCTAssertEqual(sanitizedEvents[3]["count"] as? Int, 2)

        // Privacy guarantee: `voice.asr_fffd_sanitized` lines must NEVER contain raw user transcript text.
        let rawLines = try readRawTelemetryLines(at: eventsURL).filter { $0.contains("voice.asr_fffd_sanitized") }
        XCTAssertEqual(rawLines.count, 4)
        for line in rawLines {
            XCTAssertFalse(line.contains("SkyDev"), "Diagnostic event must never log raw user text")
            XCTAssertFalse(line.contains("刚才听到"), "Diagnostic event must never log raw CJK user text")
            XCTAssertFalse(line.contains("\u{FFFD}"), "Diagnostic event must never embed U+FFFD payload")
        }
    }

    func testIssue107ResponsesVoiceDirectTransportForwardsSanitizedFinalAndGuardsMockTransports() async throws {
        // Part A: Real AzureTranscriptionClient -> ResponsesVoiceDirectTransport logs ONCE and forwards clean Final.
        do {
            let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
            defer { cleanup() }

            let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
            let sttClient = AzureTranscriptionClient(
                config: envCfg,
                configuration: AzureTranscriptionConfiguration(
                    model: .streamingASR,
                    turnDetectionMode: .manualCommit,
                    idleDormancySeconds: 0
                ),
                outboundSenderOverride: { _ in },
                turnPredictor: nil,
                useDefaultTurnPredictor: false,
                speechDetector: nil,
                useDefaultSpeechDetector: false,
                telemetry: telemetry
            )
            let transport = ResponsesVoiceDirectTransport(
                config: envCfg,
                telemetry: telemetry,
                transcriptionClient: sttClient
            )
            let eventBox = RealtimeEventBox()
            await transport.setEventHandler { eventBox.append($0) }
            try await transport.connectVoiceIfNeeded()

            await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_107_t"}}"#)
            await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_107_t","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
            await sttClient.handleServerEventJSON(
                #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_t1","transcript":"打开 \uFFFD 备忘录"}"#
            )

            let receivedFinal = await waitUntil {
                eventBox.events.contains {
                    if case .userTranscript(_, let isFinal, _, _) = $0 { return isFinal }
                    return false
                }
            }
            XCTAssertTrue(receivedFinal)
            let forwardedFinals = eventBox.events.compactMap { event -> String? in
                if case .userTranscript(let text, let isFinal, _, _) = event, isFinal { return text }
                return nil
            }
            XCTAssertEqual(forwardedFinals, ["打开 备忘录"])

            telemetry.flush()
            let records = try readTelemetryRecords(at: eventsURL)
            let sanitizedEvents = records.filter { ($0["name"] as? String) == "voice.asr_fffd_sanitized" }
            XCTAssertEqual(sanitizedEvents.count, 1, "Must log exactly once without duplicate transport telemetry")
        }

        // Part B: Defense-in-depth when a custom/mock AzureTranscriptionTransport emits U+FFFD directly.
        do {
            let (telemetry, eventsURL, cleanup) = try makeTelemetryLogger()
            defer { cleanup() }

            let envCfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
            let mockSTT = MockDirtyTranscriptionTransport()
            let transport = ResponsesVoiceDirectTransport(
                config: envCfg,
                telemetry: telemetry,
                transcriptionClient: mockSTT
            )
            let eventBox = RealtimeEventBox()
            await transport.setEventHandler { eventBox.append($0) }
            try await transport.connectVoiceIfNeeded()

            await mockSTT.emit(
                .intermediateHypothesis("hello \u{FFFD} world", itemID: "m1", metrics: nil),
                telemetryUtteranceID: "u_mock_1"
            )
            await mockSTT.emit(
                .completed(itemID: "m1", transcript: "好的， \u{FFFD}SkyDev", metrics: nil),
                telemetryUtteranceID: "u_mock_1"
            )

            let received = await waitUntil {
                eventBox.events.contains {
                    if case .userTranscript(_, let isFinal, _, _) = $0 { return isFinal }
                    return false
                }
            }
            XCTAssertTrue(received)

            let partials = eventBox.events.compactMap { event -> String? in
                if case .userTranscript(let text, let isFinal, _, _) = event, !isFinal { return text }
                return nil
            }
            let finals = eventBox.events.compactMap { event -> String? in
                if case .userTranscript(let text, let isFinal, _, _) = event, isFinal { return text }
                return nil
            }
            XCTAssertEqual(partials, ["hello world"])
            XCTAssertEqual(finals, ["好的， SkyDev"])

            telemetry.flush()
            let records = try readTelemetryRecords(at: eventsURL)
            let sanitizedEvents = records.filter { ($0["name"] as? String) == "voice.asr_fffd_sanitized" }
            XCTAssertEqual(sanitizedEvents.count, 2)
            XCTAssertEqual(sanitizedEvents[0]["count"] as? Int, 1)
            XCTAssertEqual(sanitizedEvents[1]["count"] as? Int, 1)
        }
    }
}
