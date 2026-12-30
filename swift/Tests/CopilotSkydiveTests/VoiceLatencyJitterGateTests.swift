import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Simulation Helpers

/// Fixed-seed SplitMix64 PRNG so the 10x50 jitter gate is 100% deterministic across machines and CI.
private struct DeterministicSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Returns a deterministic uniform Double in `[lower, upper]`.
    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(UInt64(1) << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    /// Returns a deterministic uniform Int in `range`.
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

private final class JitterMockClock: @unchecked Sendable {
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

private final class JitterSequencePredictor: AcousticTurnPredictor, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Double?]
    private var fallback: Double?
    private var inferenceMs: Double
    private(set) var callCount = 0

    init(responses: [Double?], fallback: Double? = nil, inferenceMs: Double = 7.0) {
        self.responses = responses
        self.fallback = fallback
        self.inferenceMs = inferenceMs
    }

    func reset(responses: [Double?], fallback: Double? = nil, inferenceMs: Double = 7.0) {
        lock.withLock {
            self.responses = responses
            self.fallback = fallback
            self.inferenceMs = inferenceMs
        }
    }

    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        predictEndOfTurnWithTiming(pcm24kMono: pcm24kMono)?.probability
    }

    func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        let prob = responses.isEmpty ? fallback : responses.removeFirst()
        guard let prob else { return nil }
        return AcousticTurnPrediction(probability: prob, inferenceMs: inferenceMs)
    }
}

private final class JitterCommitHookBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?

    func set(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func fire() {
        let cb = lock.withLock { handler }
        cb?()
    }
}

private final class JitterEventCollector: @unchecked Sendable {
    struct Entry: Sendable {
        let event: AzureTranscriptionEvent
        let telemetryUtteranceID: String?
        let timestamp: TimeInterval
    }

    private let lock = NSLock()
    private var commitCount = 0
    private var clearCount = 0
    private var entriesList: [Entry] = []

    func reset() {
        lock.withLock {
            commitCount = 0
            clearCount = 0
            entriesList.removeAll(keepingCapacity: true)
        }
    }

    func recordOutboundJSON(_ raw: String) {
        if raw.contains("\"input_audio_buffer.commit\"") {
            lock.withLock { commitCount += 1 }
        } else if raw.contains("\"input_audio_buffer.clear\"") {
            lock.withLock { clearCount += 1 }
        }
    }

    func recordEvent(_ event: AzureTranscriptionEvent, telemetryUtteranceID: String?, at timestamp: TimeInterval) {
        lock.withLock {
            entriesList.append(Entry(event: event, telemetryUtteranceID: telemetryUtteranceID, timestamp: timestamp))
        }
    }

    var outboundCommitCount: Int {
        lock.withLock { commitCount }
    }

    var outboundClearCount: Int {
        lock.withLock { clearCount }
    }

    var entries: [Entry] {
        lock.withLock { entriesList }
    }

    var completedEntries: [(itemID: String, transcript: String, metrics: SpeechUtteranceMetrics?, uid: String?, timestamp: TimeInterval)] {
        lock.withLock {
            entriesList.compactMap { entry in
                if case .completed(let itemID, let transcript, let metrics) = entry.event {
                    return (itemID, transcript, metrics, entry.telemetryUtteranceID, entry.timestamp)
                }
                return nil
            }
        }
    }

    var speechStoppedCount: Int {
        lock.withLock {
            entriesList.filter {
                if case .speechStopped = $0.event { return true }
                return false
            }.count
        }
    }

    var commitTimedOutCount: Int {
        lock.withLock {
            entriesList.filter {
                if case .commitTimedOut = $0.event { return true }
                return false
            }.count
        }
    }

    var discardedReasons: [SpeechDiscardReason] {
        lock.withLock {
            entriesList.compactMap { entry in
                if case .speechDiscarded(let reason) = entry.event { return reason }
                return nil
            }
        }
    }
}

private final class JitterResponsesCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    func record(_ body: String) {
        lock.withLock { bodies.append(body) }
    }

    var count: Int { lock.withLock { bodies.count } }
    var values: [String] { lock.withLock { bodies } }
}

private struct JitterScheduledServerEvent: Sendable {
    let fireAt: TimeInterval
    let json: String
}

private final class JitterScheduledQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [JitterScheduledServerEvent] = []

    func append(fireAt: TimeInterval, json: String) {
        lock.withLock {
            items.append(JitterScheduledServerEvent(fireAt: fireAt, json: json))
        }
    }

    func maxFireAt() -> TimeInterval? {
        lock.withLock { items.map(\.fireAt).max() }
    }

    func takeDue(upTo now: TimeInterval) -> [String] {
        lock.withLock {
            items.sort { $0.fireAt < $1.fireAt }
            var due: [String] = []
            while let first = items.first, first.fireAt <= now + 1e-6 {
                due.append(items.removeFirst().json)
            }
            return due
        }
    }
}

// MARK: - VoiceLatencyJitterGateTests

final class VoiceLatencyJitterGateTests: XCTestCase {

    // MARK: - Audio & Statistics Helpers

    /// Generates a deterministic mono PCM16 sine wave calibrated to `targetRMS` (uses an exact integer
    /// number of cycles per chunk so linear RMS matches `targetRMS` regardless of `sampleRate`).
    private static func makeSinePCM16(
        durationMs: Int = 40,
        sampleRate: Int = 24_000,
        frequencyHz: Double = 300.0,
        targetRMS: Double
    ) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * frequencyHz * Double(i) / Double(sampleRate)
            let value = peakAmplitude * sin(phase)
            let sample = Int16(clamping: Int((value * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static let speechNear40ms = makeSinePCM16(durationMs: 40, targetRMS: 0.06)
    private static let speechFar008_40ms = makeSinePCM16(durationMs: 40, targetRMS: 0.008)
    private static let speechFar012_40ms = makeSinePCM16(durationMs: 40, targetRMS: 0.012)
    private static let noiseFloor40ms = makeSinePCM16(durationMs: 40, targetRMS: 0.002)

    /// 1 kHz (40 samples = exact 40.0ms, 5 full cycles at 125 Hz) calibrated PCM16 fixtures for the
    /// 500-trial jitter gate so Debug `-Onone` runs in <1s while exercising identical 40ms VAD timing & RMS math.
    private static let gateSampleRate = 1_000
    private static let gateSpeechNear40ms = makeSinePCM16(durationMs: 40, sampleRate: gateSampleRate, frequencyHz: 125.0, targetRMS: 0.06)
    private static let gateSpeechFar008_40ms = makeSinePCM16(durationMs: 40, sampleRate: gateSampleRate, frequencyHz: 125.0, targetRMS: 0.008)
    private static let gateSpeechFar012_40ms = makeSinePCM16(durationMs: 40, sampleRate: gateSampleRate, frequencyHz: 125.0, targetRMS: 0.012)
    private static let gateNoiseFloor40ms = makeSinePCM16(durationMs: 40, sampleRate: gateSampleRate, frequencyHz: 125.0, targetRMS: 0.002)
    private static let gateVADConfig = HybridVoiceActivityDetector.Configuration(sampleRate: gateSampleRate)

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let rank = min(Double(sorted.count - 1), max(0.0, (p / 100.0) * Double(sorted.count - 1)))
        let lower = Int(floor(rank))
        let upper = Int(ceil(rank))
        if lower == upper { return sorted[lower] }
        let frac = rank - Double(lower)
        return sorted[lower] + frac * (sorted[upper] - sorted[lower])
    }

    private func makeRetinaFrame() throws -> CapturedFrame {
        // Non-1.0 ptScale fixture (1280x720 picture -> 2560x1440 screen, ptScale = 2.0).
        let imageWidth = 1280
        let imageHeight = 720
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: imageWidth,
                height: imageHeight,
                bitsPerComponent: 8,
                bytesPerRow: imageWidth * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.15, green: 0.18, blue: 0.22, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: 701,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 44, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
    }

    private func makeReadyClient(
        config: EnvConfig,
        vadConfiguration: HybridVoiceActivityDetector.Configuration = .default,
        predictor: any AcousticTurnPredictor,
        clock: JitterMockClock,
        collector: JitterEventCollector,
        commitTimeoutSeconds: Double = 3.0,
        telemetry: TelemetryLogger = TelemetryLogger(enabledOverride: false),
        onOutboundCommit: (@Sendable () -> Void)? = nil
    ) async throws -> AzureTranscriptionClient {
        let client = AzureTranscriptionClient(
            config: config,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                sampleRate: vadConfiguration.sampleRate,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadConfiguration,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: commitTimeoutSeconds,
                stallRecoveryTimeoutThreshold: 2
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.commit\"") {
                    onOutboundCommit?()
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_pr_d"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_pr_d","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
        return client
    }

    private func drainDueEvents(
        _ queue: JitterScheduledQueue,
        upTo now: TimeInterval,
        client: AzureTranscriptionClient
    ) async {
        for json in queue.takeDue(upTo: now) {
            await client.handleServerEventJSON(json)
        }
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: Double = 1.5,
        pollIntervalNs: UInt64 = 5_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return await condition()
    }

    // MARK: - 1. Deterministic 10 x 50 = 500 Trial Latency Jitter Gate

    /// Models 10 diverse utterance profiles x 50 deterministic runs = 500 trials under fixed seed
    /// and asserts hard PR-D quantitative release gates (0 premature dispatches, 0 dropped/duplicated
    /// continuation segments, >= 300ms P90 latency reduction on max-silence turns vs disabled control,
    /// tightened tail spread, and 0 leaked holds/permits/timers/tentative state).
    @MainActor
    func testDeterministic10x50LatencyJitterGate() async throws {
        let wallStart = ProcessInfo.processInfo.systemUptime
        var rng = DeterministicSplitMix64(seed: 0x534B_5944_4956_4550)
        let runsPerProfile = 50

        var trialsExecuted = 0
        var prematureDispatchesDuringContinuation = 0
        var droppedOrDuplicatedContinuationSegments = 0
        var duplicateServerCommitsOnPromotion = 0
        var farFieldFalseCommits = 0
        var leakedHoldsPermitsOrTimers = 0

        var early400LatenciesMs: [Double] = []
        var early400DisabledLatenciesMs: [Double] = []
        var standard480LatenciesMs: [Double] = []
        var standard480DisabledLatenciesMs: [Double] = []
        var guardFlipLatenciesMs: [Double] = []
        var guardFlipDisabledLatenciesMs: [Double] = []
        var maxSilenceTentativeFastLatenciesMs: [Double] = []
        var maxSilenceFastDisabledLatenciesMs: [Double] = []
        var maxSilenceTentativeSlowLatenciesMs: [Double] = []
        var maxSilenceDisabledControlLatenciesMs: [Double] = []
        var continuationMergeLatenciesMs: [Double] = []

        // Shared silent telemetry so 500 trials allocate zero redundant queues and produce unique utterance IDs.
        let silentTelemetry = TelemetryLogger(enabledOverride: false)

        // Shared isolated DesktopSession for Profile 7 (active-turn steering/brake during tentative window)
        // and Profile 8 (active-turn ASR failure/timeout during tentative window).
        _ = NSApplication.shared
        let sharedFrame = try makeRetinaFrame()

        // --- Profile 1: 400ms@0.91 clear endings (PR-B early stepped untouched; paired real disabled control) ---
        do {
            let clock = JitterMockClock(start: 100.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], inferenceMs: 6.0)
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry
            )
            let disabledClock = JitterMockClock(start: 150.0)
            let disabledCollector = JitterEventCollector()
            let disabledPredictor = JitterSequencePredictor(responses: [], inferenceMs: 6.0)
            let disabledClient = try await makeReadyClient(
                config: EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": "0"]),
                vadConfiguration: Self.gateVADConfig,
                predictor: disabledPredictor,
                clock: disabledClock,
                collector: disabledCollector,
                telemetry: silentTelemetry
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                disabledCollector.reset()
                let inferMs = rng.nextDouble(in: 4.0...12.0)
                let asrMs = rng.nextDouble(in: 280.0...480.0)
                let speechFrames = rng.nextInt(in: 4...8)
                let prob = rng.nextDouble(in: 0.92...0.99)
                predictor.reset(responses: [prob], inferenceMs: inferMs)
                disabledPredictor.reset(responses: [prob], inferenceMs: inferMs)

                for _ in 0..<speechFrames {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                for _ in 0..<10 { // 400ms silence -> early stepped commit
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                XCTAssertEqual(collector.outboundCommitCount, 1, "Profile 1 run \(run)")
                XCTAssertEqual(collector.speechStoppedCount, 1, "Profile 1 run \(run)")
                clock.advance(ms: asrMs)
                await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p1_\#(run)"}"#)
                await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p1_\#(run)","transcript":"打开设置"}"#)

                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1)
                XCTAssertEqual(finals.first?.transcript, "打开设置")
                let tentativeMs = (finals[0].timestamp - lastVoicedAt) * 1000.0
                early400LatenciesMs.append(tentativeMs)

                // Paired real disabled run with identical audio, Smart-Turn prob, and ASR RTT
                for _ in 0..<speechFrames {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let disabledVoicedAt = disabledClock.now
                for _ in 0..<10 {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                disabledClock.advance(ms: asrMs)
                await disabledClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p1d_\#(run)"}"#)
                await disabledClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p1d_\#(run)","transcript":"打开设置"}"#)
                let disabledFinals = disabledCollector.completedEntries
                XCTAssertEqual(disabledFinals.count, 1)
                let disabledMs = (disabledFinals[0].timestamp - disabledVoicedAt) * 1000.0
                early400DisabledLatenciesMs.append(disabledMs)
                XCTAssertEqual(tentativeMs, disabledMs, accuracy: 0.01, "400ms@0.91 must match disabled baseline exactly")

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative {
                    leakedHoldsPermitsOrTimers += 1
                }
            }
        }

        // --- Profile 2: 480ms@0.50 standard endings (PR-B standard probe untouched; paired real disabled control) ---
        do {
            let clock = JitterMockClock(start: 200.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], inferenceMs: 6.0)
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry
            )
            let disabledClock = JitterMockClock(start: 250.0)
            let disabledCollector = JitterEventCollector()
            let disabledPredictor = JitterSequencePredictor(responses: [], inferenceMs: 6.0)
            let disabledClient = try await makeReadyClient(
                config: EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": "0"]),
                vadConfiguration: Self.gateVADConfig,
                predictor: disabledPredictor,
                clock: disabledClock,
                collector: disabledCollector,
                telemetry: silentTelemetry
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                disabledCollector.reset()
                let inferMs = rng.nextDouble(in: 4.0...12.0)
                let asrMs = rng.nextDouble(in: 280.0...480.0)
                let speechFrames = rng.nextInt(in: 4...8)
                let probs: [Double?] = [rng.nextDouble(in: 0.60...0.88), rng.nextDouble(in: 0.55...0.89)]
                predictor.reset(responses: probs, inferenceMs: inferMs)
                disabledPredictor.reset(responses: probs, inferenceMs: inferMs)

                for _ in 0..<speechFrames {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                for _ in 0..<12 { // 480ms silence -> standard commit
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                XCTAssertEqual(collector.outboundCommitCount, 1, "Profile 2 run \(run)")
                XCTAssertEqual(collector.speechStoppedCount, 1, "Profile 2 run \(run)")
                clock.advance(ms: asrMs)
                await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p2_\#(run)"}"#)
                await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p2_\#(run)","transcript":"Open Finder"}"#)

                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1)
                let tentativeMs = (finals[0].timestamp - lastVoicedAt) * 1000.0
                standard480LatenciesMs.append(tentativeMs)

                // Paired real disabled run
                for _ in 0..<speechFrames {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let disabledVoicedAt = disabledClock.now
                for _ in 0..<12 {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                disabledClock.advance(ms: asrMs)
                await disabledClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p2d_\#(run)"}"#)
                await disabledClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p2d_\#(run)","transcript":"Open Finder"}"#)
                let disabledFinals = disabledCollector.completedEntries
                XCTAssertEqual(disabledFinals.count, 1)
                let disabledMs = (disabledFinals[0].timestamp - disabledVoicedAt) * 1000.0
                standard480DisabledLatenciesMs.append(disabledMs)
                XCTAssertEqual(tentativeMs, disabledMs, accuracy: 0.01, "480ms@0.50 must match disabled baseline exactly")

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                if pendingCount != 0 || hasChain { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 3: 800..1200ms Smart-Turn flip (paired real tentative vs disabled runs) ---
        do {
            let clock = JitterMockClock(start: 300.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let hook = JitterCommitHookBox()
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry,
                onOutboundCommit: { hook.fire() }
            )
            let disabledClock = JitterMockClock(start: 350.0)
            let disabledCollector = JitterEventCollector()
            let disabledPredictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let disabledHook = JitterCommitHookBox()
            let disabledClient = try await makeReadyClient(
                config: EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": "0"]),
                vadConfiguration: Self.gateVADConfig,
                predictor: disabledPredictor,
                clock: disabledClock,
                collector: disabledCollector,
                telemetry: silentTelemetry,
                onOutboundCommit: { disabledHook.fire() }
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                disabledCollector.reset()
                let inferMs = rng.nextDouble(in: 5.0...13.0)
                let asrMs = rng.nextDouble(in: 300.0...520.0)
                let flipIndex = rng.nextInt(in: 0...3) // 0->880ms, 1->960ms, 2->1040ms, 3->1120ms
                var probs: [Double?] = (0..<(6 + flipIndex)).map { _ in rng.nextDouble(in: 0.05...0.40) }
                probs.append(rng.nextDouble(in: 0.55...0.95))
                predictor.reset(responses: probs, fallback: 0.10, inferenceMs: inferMs)
                disabledPredictor.reset(responses: probs, fallback: 0.10, inferenceMs: inferMs)

                let scheduled = JitterScheduledQueue()
                let commitCounter = SharedLockedBox<Int>(0)
                hook.set {
                    var idx = 0
                    commitCounter.mutate { $0 += 1; idx = $0 }
                    scheduled.append(
                        fireAt: clock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p3_\#(run)_\#(idx)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p3_\#(run)_\#(idx)","transcript":"检查日历"}"#
                    )
                }
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                let flipFrames = 20 + (flipIndex + 1) * 2 // 22, 24, 26, or 28 frames (880..1120ms)
                for frame in 1...flipFrames {
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                    if frame == 20 {
                        XCTAssertEqual(collector.outboundCommitCount, 1, "Tentative commit must fire at 800ms")
                        XCTAssertEqual(collector.speechStoppedCount, 0, "Must hold release during guard window")
                    }
                }
                if collector.outboundCommitCount != 1 {
                    duplicateServerCommitsOnPromotion += 1
                }
                XCTAssertEqual(collector.speechStoppedCount, 1, "Promotion at Smart-Turn flip must emit speechStopped once")

                if let lastDue = scheduled.maxFireAt(), lastDue > clock.now {
                    clock.advance(ms: (lastDue - clock.now) * 1000.0 + 1.0)
                }
                await drainDueEvents(scheduled, upTo: clock.now, client: client)

                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1)
                XCTAssertEqual(finals.first?.transcript, "检查日历")
                guardFlipLatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)

                // Paired real disabled run (commits only at flipFrames, NOT 800ms)
                let disabledScheduled = JitterScheduledQueue()
                disabledHook.set {
                    disabledScheduled.append(
                        fireAt: disabledClock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p3d_\#(run)"}"#
                    )
                    disabledScheduled.append(
                        fireAt: disabledClock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p3d_\#(run)","transcript":"检查日历"}"#
                    )
                }
                for _ in 0..<5 {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let disabledVoicedAt = disabledClock.now
                for frame in 1...flipFrames {
                    disabledClock.advance(ms: 40)
                    await drainDueEvents(disabledScheduled, upTo: disabledClock.now, client: disabledClient)
                    await disabledClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                    if frame == 20 {
                        XCTAssertEqual(disabledCollector.outboundCommitCount, 0)
                    }
                }
                if let lastDue = disabledScheduled.maxFireAt(), lastDue > disabledClock.now {
                    disabledClock.advance(ms: (lastDue - disabledClock.now) * 1000.0 + 1.0)
                }
                await drainDueEvents(disabledScheduled, upTo: disabledClock.now, client: disabledClient)
                let disabledFinals = disabledCollector.completedEntries
                XCTAssertEqual(disabledFinals.count, 1)
                guardFlipDisabledLatenciesMs.append((disabledFinals[0].timestamp - disabledVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 4: Full 1200ms max-silence hesitation, ASR Final arrives BEFORE 1200ms promotion (paired real disabled control) ---
        do {
            let clock = JitterMockClock(start: 400.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let hook = JitterCommitHookBox()
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry,
                onOutboundCommit: { hook.fire() }
            )
            let disabledClock = JitterMockClock(start: 450.0)
            let disabledCollector = JitterEventCollector()
            let disabledPredictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let disabledHook = JitterCommitHookBox()
            let disabledClient = try await makeReadyClient(
                config: EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": "0"]),
                vadConfiguration: Self.gateVADConfig,
                predictor: disabledPredictor,
                clock: disabledClock,
                collector: disabledCollector,
                telemetry: silentTelemetry,
                onOutboundCommit: { disabledHook.fire() }
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                disabledCollector.reset()
                let asrMs = rng.nextDouble(in: 240.0...380.0) // arrives at 1040..1180ms (< 1200ms!)
                let holdProb = rng.nextDouble(in: 0.01...0.35)
                predictor.reset(responses: [], fallback: holdProb, inferenceMs: 7.0)
                disabledPredictor.reset(responses: [], fallback: holdProb, inferenceMs: 7.0)
                let scheduled = JitterScheduledQueue()
                hook.set {
                    scheduled.append(
                        fireAt: clock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p4_\#(run)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p4_\#(run)","transcript":"打开计算器"}"#
                    )
                }
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                for frame in 1...30 { // 30 x 40ms = 1200ms
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    if frame < 30 && !collector.completedEntries.isEmpty {
                        prematureDispatchesDuringContinuation += 1
                    }
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                if collector.outboundCommitCount != 1 {
                    duplicateServerCommitsOnPromotion += 1
                }
                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1, "Pre-arrived Final must dispatch immediately at 1200ms promotion")
                XCTAssertEqual(finals.first?.transcript, "打开计算器")
                let totalLatencyMs = (finals[0].timestamp - lastVoicedAt) * 1000.0
                XCTAssertEqual(totalLatencyMs, 1200.0, accuracy: 0.5)
                maxSilenceTentativeFastLatenciesMs.append(totalLatencyMs)

                // Paired real disabled run (commits only at 1200ms, so Final arrives at 1200ms + asrMs!)
                let disabledScheduled = JitterScheduledQueue()
                disabledHook.set {
                    disabledScheduled.append(
                        fireAt: disabledClock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p4d_\#(run)"}"#
                    )
                    disabledScheduled.append(
                        fireAt: disabledClock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p4d_\#(run)","transcript":"打开计算器"}"#
                    )
                }
                for _ in 0..<5 {
                    disabledClock.advance(ms: 40)
                    await disabledClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let disabledVoicedAt = disabledClock.now
                for _ in 1...30 {
                    disabledClock.advance(ms: 40)
                    await drainDueEvents(disabledScheduled, upTo: disabledClock.now, client: disabledClient)
                    await disabledClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                if let lastDue = disabledScheduled.maxFireAt(), lastDue > disabledClock.now {
                    disabledClock.advance(ms: (lastDue - disabledClock.now) * 1000.0 + 0.1)
                }
                await drainDueEvents(disabledScheduled, upTo: disabledClock.now, client: disabledClient)
                let disabledFinals = disabledCollector.completedEntries
                XCTAssertEqual(disabledFinals.count, 1)
                maxSilenceFastDisabledLatenciesMs.append((disabledFinals[0].timestamp - disabledVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 5: Full 1200ms max-silence hesitation, ASR Final arrives AFTER 1200ms promotion ---
        var matchedSlowASRLatenciesMs: [Double] = []
        do {
            let clock = JitterMockClock(start: 500.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let hook = JitterCommitHookBox()
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry,
                onOutboundCommit: { hook.fire() }
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let asrMs = rng.nextDouble(in: 410.0...560.0) // realistic ~421ms+ cloud ASR RTT
                matchedSlowASRLatenciesMs.append(asrMs)
                predictor.reset(responses: [], fallback: rng.nextDouble(in: 0.01...0.30), inferenceMs: 7.0)
                let scheduled = JitterScheduledQueue()
                hook.set {
                    scheduled.append(
                        fireAt: clock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p5_\#(run)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p5_\#(run)","transcript":"帮我查一下天气"}"#
                    )
                }
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                for _ in 1...30 { // 1200ms
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                if collector.outboundCommitCount != 1 {
                    duplicateServerCommitsOnPromotion += 1
                }
                XCTAssertEqual(collector.speechStoppedCount, 1)
                XCTAssertTrue(collector.completedEntries.isEmpty, "ASR Final is still in flight at 1200ms")

                if let lastDue = scheduled.maxFireAt(), lastDue > clock.now {
                    clock.advance(ms: (lastDue - clock.now) * 1000.0 + 0.1)
                }
                await drainDueEvents(scheduled, upTo: clock.now, client: client)

                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1)
                XCTAssertEqual(finals.first?.transcript, "帮我查一下天气")
                maxSilenceTentativeSlowLatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 6: b38b6140-style 960ms (840..1120ms) mid-sentence continuation pauses (CJK & EN, pre/post-resume Final, 2 & 3 hops) ---
        do {
            let clock = JitterMockClock(start: 600.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.95, inferenceMs: 7.0)
            let hook = JitterCommitHookBox()
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry,
                onOutboundCommit: { hook.fire() }
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let isCJK = (run % 2 == 0)
                let isThreeHop = (run % 10 == 0)
                let pauseFrames = (run < 10) ? 24 : rng.nextInt(in: 21...28)
                let preResumeBudgetMs = Double(pauseFrames * 40 - 800)
                let fastUpperMs = max(15.0, preResumeBudgetMs - 10.0)
                let fastLowerMs = min(15.0, fastUpperMs)
                let seg1ASRMs = (run % 4 < 2)
                    ? rng.nextDouble(in: fastLowerMs...fastUpperMs)
                    : rng.nextDouble(in: 360.0...520.0)
                let seg2ASRMs = rng.nextDouble(in: 280.0...440.0)
                let seg3ASRMs = rng.nextDouble(in: 280.0...420.0)

                let seg1Text = isCJK ? "帮我打开 2048" : "Open Safari"
                let seg2Text = isCJK ? "然后你自己玩两轮儿" : "and search for Swift"
                let seg3Text = isCJK ? "最后告诉我分数" : "then summarize the result"
                let expectedMerged: String
                if isThreeHop {
                    expectedMerged = isCJK
                        ? "帮我打开 2048然后你自己玩两轮儿最后告诉我分数"
                        : "Open Safari and search for Swift then summarize the result"
                } else {
                    expectedMerged = isCJK
                        ? "帮我打开 2048然后你自己玩两轮儿"
                        : "Open Safari and search for Swift"
                }

                let holdsPerPause = 6 + max(0, (pauseFrames - 20) / 2)
                var probs: [Double?] = (0..<holdsPerPause).map { _ in 0.006 }
                if isThreeHop {
                    probs.append(contentsOf: (0..<holdsPerPause).map { _ in 0.006 })
                }
                probs.append(0.95)
                predictor.reset(responses: probs, fallback: 0.95, inferenceMs: 7.0)

                let scheduled = JitterScheduledQueue()
                let commitIdxBox = SharedLockedBox<Int>(0)
                hook.set {
                    var idx = 0
                    commitIdxBox.mutate { $0 += 1; idx = $0 }
                    let text: String
                    let delayMs: Double
                    switch idx {
                    case 1: (text, delayMs) = (seg1Text, max(10.0, seg1ASRMs))
                    case 2: (text, delayMs) = (seg2Text, seg2ASRMs)
                    default: (text, delayMs) = (seg3Text, seg3ASRMs)
                    }
                    scheduled.append(
                        fireAt: clock.now + 0.01,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p6_\#(run)_\#(idx)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + delayMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p6_\#(run)_\#(idx)","transcript":"\#(text)"}"#
                    )
                }

                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                for _ in 0..<pauseFrames {
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                    if !collector.completedEntries.isEmpty || collector.speechStoppedCount > 0 {
                        prematureDispatchesDuringContinuation += 1
                    }
                }
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                    if !collector.completedEntries.isEmpty {
                        prematureDispatchesDuringContinuation += 1
                    }
                }
                if isThreeHop {
                    for _ in 0..<pauseFrames {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: client)
                        await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                        if !collector.completedEntries.isEmpty || collector.speechStoppedCount > 0 {
                            prematureDispatchesDuringContinuation += 1
                        }
                    }
                    for _ in 0..<5 {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: client)
                        await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                        if !collector.completedEntries.isEmpty {
                            prematureDispatchesDuringContinuation += 1
                        }
                    }
                }
                let lastVoicedAt = clock.now
                for _ in 0..<10 {
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                if let lastDue = scheduled.maxFireAt(), lastDue > clock.now {
                    clock.advance(ms: (lastDue - clock.now) * 1000.0 + 1.0)
                }
                await drainDueEvents(scheduled, upTo: clock.now, client: client)

                let finals = collector.completedEntries
                if finals.count != 1 || finals.first?.transcript != expectedMerged {
                    droppedOrDuplicatedContinuationSegments += 1
                } else {
                    continuationMergeLatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)
                }
                XCTAssertEqual(collector.outboundCommitCount, isThreeHop ? 3 : 2)
                XCTAssertEqual(collector.speechStoppedCount, 1)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 7: Active-turn steering & brake during tentative window (real DesktopSession + ExecutionPermit + VoiceRouter) ---
        do {
            let suiteName = "skydive.jitter.p7.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let state = AppState(userDefaults: defaults)
            state.isVoiceActive = true
            let mockTransport = SharedMockRealtimeTransport()
            final class JitterRedirectTestRouter: LocalDecisionPredicting, @unchecked Sendable {
                func warmUp() async {}
                func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
                func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                    if input.state == .running && input.speechConfirmed {
                        if LlamaGemmaDecisionSidecar.isPureEmergencyBrake(input.text) {
                            return VoiceRouterVerdict(decision: .stop, probabilities: [.stop: 1.0], latencyMs: 0.0, shortCircuitedReason: "brake_only")
                        }
                        return VoiceRouterVerdict(decision: .redirect, probabilities: [.redirect: 0.96], latencyMs: 1.0)
                    }
                    return CloudDecisionSidecarClient.deterministicFallbackRoute(input, reason: "jitter_test")
                }
            }
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: [
                    "SKYDIVE_POINTER_MARKER": "0",
                    "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
                    "SKYDIVE_VOICE_HOLD_ENABLED": "1",
                ]),
                realtime: mockTransport,
                telemetry: silentTelemetry,
                environment: .init(
                    captureFrame: { _ in sharedFrame },
                    frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: 700) },
                    textAction: { _ in (true, nil) },
                    postActionSleep: { _ in }
                ),
                voiceRouter: JitterRedirectTestRouter()
            )
            defer { session.interrupt(playCue: false) }

            let clock = JitterMockClock(start: 700.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.12, inferenceMs: 6.0)
            let hook = JitterCommitHookBox()
            let sttClient = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry,
                onOutboundCommit: { hook.fire() }
            )

            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let isBrake = (run % 2 == 0)
                let isContinued = (run % 3 == 0)

                let priorRequestCount = await mockTransport.userTexts.count
                // Launch an active turn with an executed non-sleep command so `unacted == false` (steer/brake path).
                session.dispatchEventForTesting(.userTranscript("Type a message \(run)", isFinal: true), telemetryUtteranceID: "base_\(run)")
                let started = await waitUntil(pollIntervalNs: 500_000) { await mockTransport.userTexts.count > priorRequestCount }
                XCTAssertTrue(started)
                session.dispatchEventForTesting(.responseCreated)
                session.dispatchEventForTesting(.assistantTextDelta("text \"draft\"\nsleep 10\n"))
                _ = await waitUntil(pollIntervalNs: 500_000) { !session.effectLedger.isEmpty }

                var probs: [Double?] = Array(repeating: 0.12, count: isContinued ? 8 : 10)
                if isContinued { probs.append(0.95) }
                predictor.reset(responses: probs, fallback: isContinued ? 0.95 : 0.12, inferenceMs: 6.0)
                let scheduled = JitterScheduledQueue()
                let commitIdxBox = SharedLockedBox<Int>(0)
                hook.set {
                    var idx = 0
                    commitIdxBox.mutate { $0 += 1; idx = $0 }
                    let text: String
                    if isContinued {
                        text = idx == 1 ? "慢一点" : "先检查内容"
                    } else {
                        text = isBrake ? "停" : "改成发给小明"
                    }
                    scheduled.append(
                        fireAt: clock.now + 0.01,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p7_\#(run)_\#(idx)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + 0.25,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p7_\#(run)_\#(idx)","transcript":"\#(text)"}"#
                    )
                }
                // Bridge STT events straight into DesktopSession synchronously on MainActor after each chunk.
                var bridgedIndex = 0
                func pumpBridgedEvents() {
                    let all = collector.entries
                    while bridgedIndex < all.count {
                        let entry = all[bridgedIndex]
                        bridgedIndex += 1
                        switch entry.event {
                        case .speechStarted:
                            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .speechStopped:
                            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .speechDiscarded(let reason):
                            session.dispatchEventForTesting(.speechDiscarded(reason: reason), telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .completed(let itemID, let transcript, let metrics):
                            session.dispatchEventForTesting(
                                .userTranscript(transcript, isFinal: true, utteranceMetrics: metrics, itemID: itemID),
                                telemetryUtteranceID: entry.telemetryUtteranceID
                            )
                        case .commitTimedOut(let uttID, let itemID, let gen, _):
                            session.dispatchEventForTesting(
                                .asrCommitTimedOut(utteranceID: uttID, itemID: itemID, connectionGeneration: gen),
                                telemetryUtteranceID: entry.telemetryUtteranceID
                            )
                        default:
                            break
                        }
                    }
                }

                let permitBefore = session.executionPermit
                for _ in 0..<4 {
                    clock.advance(ms: 40)
                    await sttClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                    pumpBridgedEvents()
                }
                XCTAssertTrue(permitBefore.isHeld, "speechStarted must hold ExecutionPermit")

                if isContinued {
                    // 960ms pause (24 frames): ExecutionPermit MUST remain held across 800..960ms!
                    for _ in 0..<24 {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: sttClient)
                        await sttClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                        pumpBridgedEvents()
                        XCTAssertTrue(permitBefore.isHeld, "Permit must stay held throughout tentative continuation pause")
                    }
                    for _ in 0..<4 {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: sttClient)
                        await sttClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                        pumpBridgedEvents()
                    }
                    for _ in 0..<10 {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: sttClient)
                        await sttClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                        pumpBridgedEvents()
                    }
                } else {
                    // Branch A: 1200ms max-silence promotion; permit stays held until 1200ms promotion resolves it.
                    for frame in 1...30 {
                        clock.advance(ms: 40)
                        await drainDueEvents(scheduled, upTo: clock.now, client: sttClient)
                        await sttClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                        pumpBridgedEvents()
                        if frame < 30 {
                            XCTAssertTrue(permitBefore.isHeld, "Permit must stay held before 1200ms promotion")
                        }
                    }
                }
                if let lastDue = scheduled.maxFireAt(), lastDue > clock.now {
                    clock.advance(ms: (lastDue - clock.now) * 1000.0 + 1.0)
                }
                await drainDueEvents(scheduled, upTo: clock.now, client: sttClient)
                pumpBridgedEvents()
                await session.awaitVoiceRouterDrainForTesting()

                let steeredTexts = (session.steeringInbox.pending + session.steeringInbox.inFlight).map(\.text)
                if isContinued {
                    XCTAssertEqual(steeredTexts, ["慢一点先检查内容"])
                    XCTAssertFalse(permitBefore.isHeld)
                } else if isBrake {
                    XCTAssertTrue(permitBefore.isRevoked, "Brake during tentative window must revoke permit")
                } else {
                    XCTAssertEqual(steeredTexts, ["改成发给小明"])
                    XCTAssertFalse(permitBefore.isHeld)
                }

                let pendingCount = await sttClient.pendingASRCommits().count
                let hasChain = await sttClient.hasActiveContinuationStateForTesting()
                if session.activeVoiceHoldCountForTesting != 0 || pendingCount != 0 || hasChain {
                    leakedHoldsPermitsOrTimers += 1
                }
                session.interrupt(playCue: false)
            }
        }

        // --- Profile 8: ASR failure & PR-A timeout during tentative window (fail-closed, 0 leaked holds/timers) ---
        do {
            let suiteName = "skydive.jitter.p8.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let state = AppState(userDefaults: defaults)
            state.isVoiceActive = true
            let mockTransport = SharedMockRealtimeTransport()
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: [
                    "SKYDIVE_POINTER_MARKER": "0",
                    "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
                    "SKYDIVE_VOICE_HOLD_ENABLED": "1",
                ]),
                realtime: mockTransport,
                telemetry: silentTelemetry,
                environment: .init(captureFrame: { _ in sharedFrame }, postActionSleep: { _ in })
            )
            defer { session.interrupt(playCue: false) }

            let failClock = JitterMockClock(start: 800.0)
            let failCollector = JitterEventCollector()
            let failPredictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 6.0)
            let failClient = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: Self.gateVADConfig,
                predictor: failPredictor,
                clock: failClock,
                collector: failCollector,
                commitTimeoutSeconds: 3.0,
                telemetry: silentTelemetry
            )

            let timeoutClock = JitterMockClock(start: 850.0)
            let timeoutCollector = JitterEventCollector()
            let timeoutPredictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 6.0)
            let timeoutClient = AzureTranscriptionClient(
                config: EnvConfig(values: [:]),
                configuration: AzureTranscriptionConfiguration(
                    model: .streamingASR,
                    sampleRate: Self.gateSampleRate,
                    turnDetectionMode: .clientEnergyVAD,
                    vadConfiguration: Self.gateVADConfig,
                    endpoint: "https://example.cognitiveservices.azure.com",
                    idleDormancySeconds: 0,
                    commitFinalTimeoutSeconds: 0.01,
                    stallRecoveryTimeoutThreshold: 0
                ),
                outboundSenderOverride: { raw in timeoutCollector.recordOutboundJSON(raw) },
                turnPredictor: timeoutPredictor,
                useDefaultTurnPredictor: false,
                speechDetector: nil,
                useDefaultSpeechDetector: false,
                telemetry: silentTelemetry,
                nowProvider: { timeoutClock.now }
            )
            await timeoutClient.setContextualEventHandler { event, uid in
                timeoutCollector.recordEvent(event, telemetryUtteranceID: uid, at: timeoutClock.now)
            }
            try await timeoutClient.connect()
            await timeoutClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_p8_to"}}"#)
            await timeoutClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_p8_to","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                let isTimeoutCase = (run % 5 == 0) // 10 real PR-A timer expirations (~10ms each = ~0.1s total) + 40 server failures
                let clock = isTimeoutCase ? timeoutClock : failClock
                let collector = isTimeoutCase ? timeoutCollector : failCollector
                let sttClient = isTimeoutCase ? timeoutClient : failClient
                collector.reset()

                let priorRequestCount = await mockTransport.userTexts.count
                session.dispatchEventForTesting(.userTranscript("Send draft \(run)", isFinal: true), telemetryUtteranceID: "p8base_\(run)")
                _ = await waitUntil(pollIntervalNs: 500_000) { await mockTransport.userTexts.count > priorRequestCount }
                session.dispatchEventForTesting(.responseCreated)
                let permitBefore = session.executionPermit
                var bridgedIndex = 0
                func pumpBridgedEvents() {
                    let all = collector.entries
                    while bridgedIndex < all.count {
                        let entry = all[bridgedIndex]
                        bridgedIndex += 1
                        switch entry.event {
                        case .speechStarted:
                            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .speechStopped:
                            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .speechDiscarded(let reason):
                            session.dispatchEventForTesting(.speechDiscarded(reason: reason), telemetryUtteranceID: entry.telemetryUtteranceID)
                        case .commitTimedOut(let uttID, let itemID, let gen, _):
                            session.dispatchEventForTesting(
                                .asrCommitTimedOut(utteranceID: uttID, itemID: itemID, connectionGeneration: gen),
                                telemetryUtteranceID: entry.telemetryUtteranceID
                            )
                        default:
                            break
                        }
                    }
                }

                for _ in 0..<4 {
                    clock.advance(ms: 40)
                    await sttClient.appendAudioPCM16(Self.gateSpeechNear40ms)
                    pumpBridgedEvents()
                }
                for _ in 0..<20 { // 800ms -> tentative commit sent
                    clock.advance(ms: 40)
                    await sttClient.appendAudioPCM16(Self.gateNoiseFloor40ms)
                    pumpBridgedEvents()
                }
                XCTAssertEqual(collector.outboundCommitCount, 1)
                await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p8_\#(run)"}"#)

                if isTimeoutCase {
                    let timedOut = await waitUntil(timeoutSeconds: 1.0, pollIntervalNs: 1_000_000) {
                        collector.commitTimedOutCount == 1
                    }
                    XCTAssertTrue(timedOut, "Profile 8 timeout run \(run) must fire commitTimedOut")
                    pumpBridgedEvents()
                } else {
                    if run % 2 == 0 {
                        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"p8_\#(run)","error":{"code":"asr_error","message":"synthetic failure"}}"#)
                    } else {
                        await sttClient.handleServerEventJSON(#"{"type":"error","error":{"code":"input_audio_buffer_commit_empty","message":"buffer empty"}}"#)
                    }
                    pumpBridgedEvents()
                }

                XCTAssertTrue(permitBefore.isRevoked, "ASR failure/timeout during tentative window must fail closed and revoke permit")
                let pendingCount = await sttClient.pendingASRCommits().count
                let hasChain = await sttClient.hasActiveContinuationStateForTesting()
                let vadTentative = await sttClient.isVADTentativeCommitActiveForTesting()
                if session.activeVoiceHoldCountForTesting != 0 || pendingCount != 0 || hasChain || vadTentative {
                    leakedHoldsPermitsOrTimers += 1
                }
                session.interrupt(playCue: false)
            }
        }

        // --- Profile 9: Far-field office noise rejection (0.008 / 0.012 RMS < 0.015 floor on 0.002 mic floor) ---
        do {
            let clock = JitterMockClock(start: 900.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
            let vadCfg = HybridVoiceActivityDetector.Configuration(
                sampleRate: Self.gateSampleRate,
                speechStartThreshold: 0.005,
                speechStopThreshold: 0.004,
                minSpeechMs: 120,
                minOnsetFrames: 1,
                noiseFloorMultiplier: 0.0,
                minUtterancePeakRMS: 0.015
            )
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                vadConfiguration: vadCfg,
                predictor: predictor,
                clock: clock,
                collector: collector,
                telemetry: silentTelemetry
            )
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let farChunk = (run % 2 == 0) ? Self.gateSpeechFar008_40ms : Self.gateSpeechFar012_40ms
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(farChunk)
                }
                for _ in 0..<30 { // 1200ms silence
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                }
                if collector.outboundCommitCount != 0 {
                    farFieldFalseCommits += 1
                }
                XCTAssertEqual(collector.discardedReasons, [.farField])
                XCTAssertTrue(collector.completedEntries.isEmpty)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 10: Disabled control (`SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS=0/off/false/disabled`) ---
        do {
            let disableTokens = ["0", "off", "false", "disabled"]
            let clock = JitterMockClock(start: 1000.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 7.0)
            let hook = JitterCommitHookBox()
            var disabledClients: [AzureTranscriptionClient] = []
            for token in disableTokens {
                let c = try await makeReadyClient(
                    config: EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": token]),
                    vadConfiguration: Self.gateVADConfig,
                    predictor: predictor,
                    clock: clock,
                    collector: collector,
                    telemetry: silentTelemetry,
                    onOutboundCommit: { hook.fire() }
                )
                disabledClients.append(c)
            }
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let asrMs = matchedSlowASRLatenciesMs[run]
                let tokenIdx = run % disableTokens.count
                let token = disableTokens[tokenIdx]
                let client = disabledClients[tokenIdx]
                let scheduled = JitterScheduledQueue()
                hook.set {
                    scheduled.append(
                        fireAt: clock.now + 0.02,
                        json: #"{"type":"input_audio_buffer.committed","item_id":"p10_\#(run)"}"#
                    )
                    scheduled.append(
                        fireAt: clock.now + asrMs / 1000.0,
                        json: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p10_\#(run)","transcript":"帮我查一下天气"}"#
                    )
                }
                for _ in 0..<5 {
                    clock.advance(ms: 40)
                    await client.appendAudioPCM16(Self.gateSpeechNear40ms)
                }
                let lastVoicedAt = clock.now
                for frame in 1...30 {
                    clock.advance(ms: 40)
                    await drainDueEvents(scheduled, upTo: clock.now, client: client)
                    await client.appendAudioPCM16(Self.gateNoiseFloor40ms)
                    if frame == 20 {
                        XCTAssertEqual(collector.outboundCommitCount, 0, "Disabled control (\(token)) must NOT commit at 800ms")
                    }
                }
                XCTAssertEqual(collector.outboundCommitCount, 1)
                if let lastDue = scheduled.maxFireAt(), lastDue > clock.now {
                    clock.advance(ms: (lastDue - clock.now) * 1000.0 + 0.1)
                }
                await drainDueEvents(scheduled, upTo: clock.now, client: client)

                let finals = collector.completedEntries
                XCTAssertEqual(finals.count, 1)
                maxSilenceDisabledControlLatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                if pendingCount != 0 || hasChain { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Aggregate Quantitative Jitter Gate Assertions (100% real paired measured disabled controls) ---
        let wallElapsedSeconds = ProcessInfo.processInfo.systemUptime - wallStart

        // Compare `max_silence`-bound turns (Tentative 800ms vs real paired Disabled 0ms control)
        let tentativeMaxSilenceAll = maxSilenceTentativeFastLatenciesMs + maxSilenceTentativeSlowLatenciesMs
        let disabledMaxSilenceAll = maxSilenceFastDisabledLatenciesMs + maxSilenceDisabledControlLatenciesMs
        let tentativeSlowP50 = Self.percentile(maxSilenceTentativeSlowLatenciesMs, 50)
        let tentativeSlowP90 = Self.percentile(maxSilenceTentativeSlowLatenciesMs, 90)
        let tentativeAllP50 = Self.percentile(tentativeMaxSilenceAll, 50)
        let tentativeAllP90 = Self.percentile(tentativeMaxSilenceAll, 90)
        let controlSlowP50 = Self.percentile(maxSilenceDisabledControlLatenciesMs, 50)
        let controlSlowP90 = Self.percentile(maxSilenceDisabledControlLatenciesMs, 90)
        let controlAllP50 = Self.percentile(disabledMaxSilenceAll, 50)
        let controlAllP90 = Self.percentile(disabledMaxSilenceAll, 90)
        let guardFlipTentativeP90 = Self.percentile(guardFlipLatenciesMs, 90)
        let guardFlipDisabledP90 = Self.percentile(guardFlipDisabledLatenciesMs, 90)

        let p90ImprovementMatchedSlowMs = controlSlowP90 - tentativeSlowP90
        let p90ImprovementAllMaxSilenceMs = controlAllP90 - tentativeAllP90
        let guardFlipP90ImprovementMs = guardFlipDisabledP90 - guardFlipTentativeP90

        // Authentic paired session-wide distribution across ALL 250 endpointed runs (Profiles 1..5 tentative
        // vs exact paired real disabled runs for Profiles 1..5 — zero synthetic offsets!).
        let tentativeSessionAll = early400LatenciesMs
            + standard480LatenciesMs
            + guardFlipLatenciesMs
            + maxSilenceTentativeFastLatenciesMs
            + maxSilenceTentativeSlowLatenciesMs
        let controlSessionAll = early400DisabledLatenciesMs
            + standard480DisabledLatenciesMs
            + guardFlipDisabledLatenciesMs
            + maxSilenceFastDisabledLatenciesMs
            + maxSilenceDisabledControlLatenciesMs
        let tentativeSessionP50 = Self.percentile(tentativeSessionAll, 50)
        let tentativeSessionP90 = Self.percentile(tentativeSessionAll, 90)
        let controlSessionP50 = Self.percentile(controlSessionAll, 50)
        let controlSessionP90 = Self.percentile(controlSessionAll, 90)
        let tentativeSessionSpread = tentativeSessionP90 - tentativeSessionP50
        let controlSessionSpread = controlSessionP90 - controlSessionP50

        print("""
        [VoiceLatencyJitterGate 10x50 Authentic Paired Summary] trials=\(trialsExecuted) (+200 paired disabled controls) wall=\(String(format: "%.2f", wallElapsedSeconds))s
          max_silence slow (matched ASR): tentative P50=\(String(format: "%.1f", tentativeSlowP50))ms P90=\(String(format: "%.1f", tentativeSlowP90))ms vs control P50=\(String(format: "%.1f", controlSlowP50))ms P90=\(String(format: "%.1f", controlSlowP90))ms (P90 delta=-\(String(format: "%.1f", p90ImprovementMatchedSlowMs))ms)
          max_silence all (fast+slow):    tentative P50=\(String(format: "%.1f", tentativeAllP50))ms P90=\(String(format: "%.1f", tentativeAllP90))ms vs control P50=\(String(format: "%.1f", controlAllP50))ms P90=\(String(format: "%.1f", controlAllP90))ms (P90 delta=-\(String(format: "%.1f", p90ImprovementAllMaxSilenceMs))ms)
          guardFlip (800..1200ms flip):   tentative P90=\(String(format: "%.1f", guardFlipTentativeP90))ms vs control P90=\(String(format: "%.1f", guardFlipDisabledP90))ms (P90 delta=-\(String(format: "%.1f", guardFlipP90ImprovementMs))ms)
          session-wide paired (250 runs): tentative P50=\(String(format: "%.1f", tentativeSessionP50))ms P90=\(String(format: "%.1f", tentativeSessionP90))ms (P90-P50=\(String(format: "%.1f", tentativeSessionSpread))ms)
                                          control   P50=\(String(format: "%.1f", controlSessionP50))ms P90=\(String(format: "%.1f", controlSessionP90))ms (P90-P50=\(String(format: "%.1f", controlSessionSpread))ms)
          session-wide spread delta: -\(String(format: "%.1f", controlSessionSpread - tentativeSessionSpread))ms
        """)

        XCTAssertEqual(trialsExecuted, 500, "Must execute exactly 10 profiles x 50 runs = 500 trials")
        XCTAssertEqual(prematureDispatchesDuringContinuation, 0, "Gate: 0 premature desktop dispatches during any 800..1200ms continuation pause")
        XCTAssertEqual(droppedOrDuplicatedContinuationSegments, 0, "Gate: 0 dropped or duplicated segments on continuation merge")
        XCTAssertEqual(duplicateServerCommitsOnPromotion, 0, "Gate: 0 duplicate server commits on promotion")
        XCTAssertEqual(farFieldFalseCommits, 0, "Gate: 0 far-field false commits")
        XCTAssertEqual(leakedHoldsPermitsOrTimers, 0, "Gate: 0 leaked holds/permits/timers/tentative state across all 500 trials")
        XCTAssertGreaterThanOrEqual(p90ImprovementMatchedSlowMs, 300.0, "Gate: >= 300ms P90 improvement on matched slow max_silence turns")
        XCTAssertGreaterThanOrEqual(p90ImprovementAllMaxSilenceMs, 300.0, "Gate: >= 300ms P90 improvement across all paired max_silence turns")
        XCTAssertGreaterThanOrEqual(guardFlipP90ImprovementMs, 100.0, "Gate: >= 100ms P90 improvement on real paired 800..1200ms Smart-Turn flips")
        XCTAssertLessThan(tentativeSessionSpread, controlSessionSpread - 150.0, "Gate: real measured (P90 - P50) tail-latency jitter reduction")
        XCTAssertEqual(continuationMergeLatenciesMs.count, runsPerProfile)
    }

    // MARK: - 2. EnvConfig & VAD Configuration Validation / Clamping

    func testEnvConfigAndVADConfigurationClampingAndDisableTokens() async {
        // Default = 800ms
        XCTAssertEqual(EnvConfig(values: [:]).smartTurnTentativeCommitMs, 800)
        XCTAssertNil(EnvConfig(values: [:]).smartTurnTentativeCommitMsOverride)
        XCTAssertTrue(HybridVoiceActivityDetector.Configuration.default.hasTentativeCommit)
        XCTAssertEqual(HybridVoiceActivityDetector.Configuration.default.smartTurnTentativeCommitMs, 800)

        // All disable tokens resolve cleanly to 0 and disable tentative commit
        for token in ["0", "off", "OFF", "false", "False", "none", "disabled", " DISABLED "] {
            let env = EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": token])
            XCTAssertEqual(env.smartTurnTentativeCommitMsOverride, 0, token)
            XCTAssertEqual(env.smartTurnTentativeCommitMs, 0, token)
            let client = AzureTranscriptionClient(
                config: env,
                outboundSenderOverride: { _ in },
                useDefaultTurnPredictor: false,
                useDefaultSpeechDetector: false
            )
            let resolved = await client.currentVADConfiguration()
            XCTAssertEqual(resolved.smartTurnTentativeCommitMs, 0, token)
            XCTAssertFalse(resolved.hasTentativeCommit, token)
        }

        // Invalid values fall back safely to default 800
        for invalid in ["abc", "-100", ""] {
            let env = EnvConfig(values: ["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS": invalid])
            XCTAssertNil(env.smartTurnTentativeCommitMsOverride, invalid)
            XCTAssertEqual(env.smartTurnTentativeCommitMs, 800, invalid)
        }

        // Strict window validation: tentativeMs MUST satisfy smartTurnProbeSilenceMs < tentativeMs < smartTurnMaxSilenceMs
        let atProbe = HybridVoiceActivityDetector.Configuration(
            smartTurnProbeSilenceMs: 480,
            smartTurnMaxSilenceMs: 1200,
            smartTurnTentativeCommitMs: 480
        )
        XCTAssertFalse(atProbe.hasTentativeCommit, "tentativeMs == probeMs must disable tentative commit")

        let belowProbe = HybridVoiceActivityDetector.Configuration(
            smartTurnProbeSilenceMs: 480,
            smartTurnMaxSilenceMs: 1200,
            smartTurnTentativeCommitMs: 400
        )
        XCTAssertFalse(belowProbe.hasTentativeCommit, "tentativeMs < probeMs must disable tentative commit")

        let atMax = HybridVoiceActivityDetector.Configuration(
            smartTurnProbeSilenceMs: 480,
            smartTurnMaxSilenceMs: 1200,
            smartTurnTentativeCommitMs: 1200
        )
        XCTAssertFalse(atMax.hasTentativeCommit, "tentativeMs == maxSilenceMs must disable tentative commit")

        let aboveMax = HybridVoiceActivityDetector.Configuration(
            smartTurnProbeSilenceMs: 480,
            smartTurnMaxSilenceMs: 1200,
            smartTurnTentativeCommitMs: 1500
        )
        XCTAssertFalse(aboveMax.hasTentativeCommit, "tentativeMs > maxSilenceMs must disable tentative commit")

        let validCustom = HybridVoiceActivityDetector.Configuration(
            smartTurnProbeSilenceMs: 480,
            smartTurnMaxSilenceMs: 1200,
            smartTurnTentativeCommitMs: 900
        )
        XCTAssertTrue(validCustom.hasTentativeCommit)
    }

    // MARK: - 3. Out-of-Order Segment Completion, Noise Follow-Up Promotion & CJK/Latin Concatenation

    func testContinuationJoinRulesOutOfOrderCompletionAndNoiseFollowUpPromotion() async throws {
        // Pure concatenation rules (CJK vs Latin vs punctuation vs empty)
        XCTAssertEqual(
            AzureTranscriptionClient.joinContinuationSegments(["帮我打开 2048", "然后你自己玩两轮儿"]),
            "帮我打开 2048然后你自己玩两轮儿"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.joinContinuationSegments(["帮我打开。", "然后玩两轮"]),
            "帮我打开。然后玩两轮"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.joinContinuationSegments(["Open Safari", "and search for Swift"]),
            "Open Safari and search for Swift"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.joinContinuationSegments(["Open", ", please", "now"]),
            "Open, please now"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.joinContinuationSegments(["帮我打开 2048", ""]),
            "帮我打开 2048"
        )

        // Subtest A: Out-of-order completion (seg2 finishes BEFORE seg1!) -> MUST still emit [seg1, seg2] in order!
        do {
            let clock = JitterMockClock(start: 10.0)
            let collector = JitterEventCollector()
            // 8 holds (400, 480, 560, 640, 720, 800, 880, 960ms) across 960ms pause, then 0.95 commit after seg2
            let predictor = JitterSequencePredictor(
                responses: [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.95],
                fallback: 0.95,
                inferenceMs: 6.0
            )
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                predictor: predictor,
                clock: clock,
                collector: collector
            )
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
            for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms
            await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"oo_1"}"#)
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
            for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
            await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"oo_2"}"#)

            // Deliver seg2 BEFORE seg1!
            await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"oo_2","transcript":"and open preferences"}"#)
            XCTAssertTrue(collector.completedEntries.isEmpty, "Must hold seg2 until seg1 completes")

            await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"oo_1","transcript":"Launch Safari"}"#)
            XCTAssertEqual(collector.completedEntries.count, 1)
            XCTAssertEqual(collector.completedEntries.first?.transcript, "Launch Safari and open preferences")
            let hasChain = await client.hasActiveContinuationStateForTesting()
            XCTAssertFalse(hasChain)
        }

        // Subtest B: Brief 40ms noise burst after tentative commit (< minSpeechMs) clears ONLY seg2 and promotes seg1!
        do {
            let clock = JitterMockClock(start: 20.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
            let client = try await makeReadyClient(
                config: EnvConfig(values: [:]),
                predictor: predictor,
                clock: clock,
                collector: collector
            )
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
            for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms -> tentative fired at 800ms
            await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"nf_1"}"#)
            await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"nf_1","transcript":"打开终端"}"#)
            XCTAssertTrue(collector.completedEntries.isEmpty, "Held during continuation guard")

            // Single 40ms click/cough (< 120ms minSpeechMs) trips continuation, followed by 600ms silence -> clears seg2, promotes seg1!
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.speechNear40ms)
            for _ in 0..<15 { // 600ms silence -> short burst clear
                clock.advance(ms: 40)
                await client.appendAudioPCM16(Self.noiseFloor40ms)
            }
            XCTAssertEqual(collector.outboundCommitCount, 1, "Must NOT commit 40ms noise burst")
            XCTAssertEqual(collector.outboundClearCount, 1, "Must clear server buffer for 40ms noise burst")
            XCTAssertEqual(collector.completedEntries.count, 1, "Must promote retained seg1 without losing real user speech")
            XCTAssertEqual(collector.completedEntries.first?.transcript, "打开终端")
        }
    }

    // MARK: - 4. Telemetry Observability Verification

    func testTelemetryEventsForTentativeCommitPromotedAndContinued() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-pr-d-telemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        let envCfg = EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"])
        let telemetry = TelemetryLogger(
            config: envCfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        let clock = JitterMockClock(start: 300.0)
        let collector = JitterEventCollector()
        // Turn 1: tentative at 800ms -> promoted at 1200ms
        // Turn 2: tentative at 800ms -> resumed at 960ms -> final commit at 400ms@0.95
        let predictor = JitterSequencePredictor(
            responses: [
                // Turn 1: 10 holds (400..1120ms) -> 1200ms max_silence promotion
                0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1,
                // Turn 2: 8 holds (400..960ms) across 960ms pause -> 0.95 on seg2
                0.01, 0.01, 0.01, 0.01, 0.01, 0.01, 0.01, 0.01, 0.95,
            ],
            fallback: 0.95,
            inferenceMs: 6.5
        )
        let client = try await makeReadyClient(
            config: envCfg,
            predictor: predictor,
            clock: clock,
            collector: collector,
            telemetry: telemetry
        )

        // Turn 1 (Branch A)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<25 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 1000ms
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"tel_1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"tel_1","transcript":"打开备忘录"}"#)
        for _ in 0..<5 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 1200ms promote!

        // Turn 2 (Branch B)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms pause
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"tel_2a"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"tel_2a","transcript":"帮我打开 2048"}"#)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"tel_2b"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"tel_2b","transcript":"然后玩两轮"}"#)

        telemetry.flush()
        let records = try readTelemetryRecords(at: eventsURL)
        let tentativeCommits = records.filter { ($0["name"] as? String) == "smart_turn.tentative_commit" }
        let tentativePromoted = records.filter { ($0["name"] as? String) == "smart_turn.tentative_promoted" }
        let tentativeContinued = records.filter { ($0["name"] as? String) == "smart_turn.tentative_continued" }

        XCTAssertEqual(tentativeCommits.count, 2)
        XCTAssertEqual(tentativePromoted.count, 1)
        XCTAssertEqual(tentativeContinued.count, 1)

        let promo = try XCTUnwrap(tentativePromoted.first)
        XCTAssertEqual(promo["promotion_reason"] as? String, "max_silence")
        XCTAssertEqual(promo["final_already_ready"] as? Bool, true)
        XCTAssertEqual(promo["endpoint_latency_ms"] as? Double ?? -1, 1200.0, accuracy: 0.5)
        XCTAssertEqual(promo["saved_wait_ms"] as? Double ?? -1, 400.0, accuracy: 1.0)

        let cont = try XCTUnwrap(tentativeContinued.first)
        XCTAssertEqual(cont["pause_ms"] as? Double ?? -1, 960.0, accuracy: 0.5)
        XCTAssertEqual(cont["final_already_ready"] as? Bool, true)
    }

    // MARK: - 5. End-to-End DesktopSession + ResponsesVoiceDirectTransport (Branch A, Branch B, & Mute Hygiene)

    @MainActor
    func testDesktopSessionEndToEndTentativePromotionContinuationAndMuteHygiene() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.pr-d.e2e.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let envCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
        ])
        let clock = JitterMockClock(start: 1000.0)
        let collector = JitterEventCollector()
        // Turn 1 (Branch A): 10 holds -> 1200ms promote
        // Turn 2 (Branch B b38b6140): 8 holds across 960ms pause -> seg2 commits at 400ms@0.95
        // Turn 3 (Mute mid-guard): 7 holds (400..880ms) -> tentative at 800ms -> user mutes at 880ms -> late Final suppressed
        // Turn 4 (Post-unmute clean turn): 400ms@0.95 clean commit
        let predictor = JitterSequencePredictor(
            responses: [
                0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1,
                0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.95,
                0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1,
                0.96,
            ],
            fallback: 0.96,
            inferenceMs: 6.0
        )

        let sttClient = try await makeReadyClient(
            config: envCfg,
            predictor: predictor,
            clock: clock,
            collector: collector
        )
        let responsesCapture = JitterResponsesCaptureBox()
        let responsesClient = ResponsesClient(
            config: envCfg,
            model: "gpt-4.1",
            instructions: "Test instructions",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test"] },
            streamExecutorOverride: { request in
                let rawBody = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                responsesCapture.record(rawBody)
                let sse = """
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_\(responsesCapture.count)"}}

                event: response.output_text.delta
                data: {"type":"response.output_text.delta","delta":"stop\\n"}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_\(responsesCapture.count)","status":"completed"}}

                """
                return ResponsesHTTPStreamResponse(
                    statusCode: 200,
                    chunks: AsyncThrowingStream { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                )
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: envCfg,
            telemetry: TelemetryLogger(enabledOverride: false),
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )
        let frame = try makeRetinaFrame()
        let state = AppState(userDefaults: defaults)
        let session = DesktopSession(
            state: state,
            config: envCfg,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: .init(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 901) },
                micPermission: { true },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        defer { session.stopAll(triggerConsolidation: false, playCue: false) }

        session.startVoiceSession()
        let voiceReady = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(voiceReady)
        try await transport.connectVoiceIfNeeded()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"e2e_1"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"e2e_1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // 1. Branch A: tentative at 800ms, Final arrives at 1000ms (held), promoted at 1200ms -> dispatches 1 request!
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<25 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 1000ms
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"e2e_a"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e2e_a","transcript":"打开计算器"}"#)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(responsesCapture.count, 0, "Must NOT dispatch before 1200ms promotion")

        for _ in 0..<5 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 1200ms
        let dispatchedA = await waitUntil { responsesCapture.count == 1 && state.phase == .listening }
        XCTAssertTrue(dispatchedA)
        XCTAssertTrue(responsesCapture.values[0].contains("打开计算器"))

        // 2. Branch B: b38b6140 960ms pause -> 0 premature dispatches -> 1 merged CJK prompt!
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"e2e_b1"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e2e_b1","transcript":"帮我打开 2048"}"#)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(responsesCapture.count, 1, "Must NOT prematurely dispatch seg1 during 960ms pause")

        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) }
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"e2e_b2"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e2e_b2","transcript":"然后你自己玩两轮儿"}"#)

        let dispatchedB = await waitUntil { responsesCapture.count == 2 && state.phase == .listening }
        XCTAssertTrue(dispatchedB)
        XCTAssertTrue(responsesCapture.values[1].contains("帮我打开 2048然后你自己玩两轮儿"))

        // 3. Mute mid-guard (at 880ms after 800ms tentative commit): suppresses late seg1 Final & prevents post-unmute leakage!
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<22 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 880ms
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"e2e_muted"}"#)
        session.toggleMute()
        let clearedAfterMute = await waitUntil {
            let hasChain = await sttClient.hasActiveContinuationStateForTesting()
            let pending = await sttClient.pendingASRCommits().count
            return !hasChain && pending == 0
        }
        XCTAssertTrue(clearedAfterMute, "Muting mid-guard must clear tentative chain and suppress pending tentative slot")

        // Late Final for muted tentative commit arrives -> MUST be suppressed!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e2e_muted","transcript":"静音前的幽灵指令"}"#)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(responsesCapture.count, 2, "Suppressed pre-mute Final must never dispatch")

        // 4. Unmute and speak a brand-new utterance -> MUST dispatch cleanly with ZERO leakage from pre-mute!
        session.toggleMute()
        XCTAssertFalse(state.isMuted)
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) }
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"e2e_clean"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"e2e_clean","transcript":"打开日历"}"#)

        let dispatchedClean = await waitUntil { responsesCapture.count == 3 && state.phase == .listening }
        XCTAssertTrue(dispatchedClean)
        XCTAssertTrue(responsesCapture.values[2].contains("打开日历"))
        XCTAssertFalse(responsesCapture.values[2].contains("静音前的幽灵指令"))
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)
    }

    // MARK: - 6. Focused P1 Concurrency / Ownership Regressions & TTFT-4 Speculative Partial ASR E2E

    /// P1 #1: When a brief noise burst in segment 2 triggers `input_audio_buffer.clear`, the chain must
    /// remain registered (`.promotingAfterNoiseClear`) across `await sendJSON(clear)` so an arriving
    /// segment-1 Final during suspension is absorbed into the chain and emitted strictly AFTER `.speechStopped`.
    func testP1_1SuspendedNoiseClearAbsorbsArrivingSeg1FinalAndPreservesSpeechStoppedOrdering() async throws {
        let clock = JitterMockClock(start: 2000.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let clearEntered = SharedLockedBox<Bool>(false)
        let clearResume = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.clear\"") {
                    try await withCheckedThrowingContinuation { cont in
                        clearResume.mutate { $0 = cont }
                        clearEntered.mutate { $0 = true }
                    }
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"p1_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"p1_1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Seg 1 speech + 960ms pause -> tentative commit fires at 800ms
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.outboundCommitCount, 1)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"p1_1_seg1"}"#)

        // Single 40ms noise burst (< 120ms minSpeechMs) + 14 silence frames (560ms)
        clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms)
        for _ in 0..<14 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        // 15th silence frame (600ms) triggers `input_audio_buffer.clear` and suspends inside `sendJSON`!
        let clearTriggerTask = Task {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        let suspendedInClear = await waitUntil(pollIntervalNs: 1_000_000) { clearEntered.value }
        XCTAssertTrue(suspendedInClear, "Must suspend inside sendJSON(clear)")

        // WHILE suspended in `clear`, seg 1's Final arrives! It MUST NOT escape before `.speechStopped`!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"p1_1_seg1","transcript":"打开终端"}"#)
        XCTAssertTrue(collector.completedEntries.isEmpty, "Seg-1 Final must NOT escape as standalone .completed during clear suspension")
        XCTAssertEqual(collector.speechStoppedCount, 0, ".speechStopped must wait until clear completes")

        // Resume `clear` -> chain must promote cleanly with strict ordering: speechStarted -> speechStopped -> completed!
        var contToResume: CheckedContinuation<Void, Error>?
        clearResume.mutate { contToResume = $0; $0 = nil }
        contToResume?.resume()
        await clearTriggerTask.value

        let kinds: [String] = collector.entries.compactMap { entry in
            switch entry.event {
            case .speechStarted: return "started"
            case .speechStopped: return "stopped"
            case .completed(_, let t, _): return "completed:\(t)"
            default: return nil
            }
        }
        XCTAssertEqual(kinds, ["started", "stopped", "completed:打开终端"])
        let pending = await client.pendingASRCommits().count
        let hasChain = await client.hasActiveContinuationStateForTesting()
        XCTAssertEqual(pending, 0)
        XCTAssertFalse(hasChain)
    }

    /// P1 #2: When tentative utterance A's `sendJSON(commit)` fails late after a reconnect advances
    /// `connectionGeneration` and live utterance B has started, A's rollback MUST NOT reset B's VAD,
    /// `activeTelemetryUtteranceID`, or pending slots.
    func testP1_2LateTentativeSendFailureAfterReconnectDoesNotCorruptYoungerUtteranceB() async throws {
        let clock = JitterMockClock(start: 2100.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let commitCalls = SharedLockedBox<Int>(0)
        let firstCommitEntered = SharedLockedBox<Bool>(false)
        let firstCommitCont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.commit\"") {
                    var callNum = 0
                    commitCalls.mutate { $0 += 1; callNum = $0 }
                    if callNum == 1 {
                        try await withCheckedThrowingContinuation { cont in
                            firstCommitCont.mutate { $0 = cont }
                            firstCommitEntered.mutate { $0 = true }
                        }
                    }
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"gen1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"gen1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Utterance A hits 800ms -> tentative commit suspends on gen 1!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<19 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        let uttATask = Task {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        let suspended = await waitUntil(pollIntervalNs: 1_000_000) { firstCommitEntered.value }
        XCTAssertTrue(suspended)

        // Reconnect into generation 2 while A's old send is still suspended!
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"gen2"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"gen2","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Start younger utterance B on generation 2 (speaking actively)
        predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        let discardsBeforeLateFail = collector.discardedReasons.count

        // NOW fail utterance A's stale gen-1 commit send!
        var contToFail: CheckedContinuation<Void, Error>?
        firstCommitCont.mutate { contToFail = $0; $0 = nil }
        contToFail?.resume(throwing: AzureTranscriptionError.notConnected)
        await uttATask.value

        // Must NOT emit commitFailed or wipe younger utterance B's VAD/UID!
        XCTAssertEqual(collector.discardedReasons.count, discardsBeforeLateFail, "Stale gen-1 send failure must not emit commitFailed on gen 2")

        // Finish utterance B (400ms@0.96 -> commits & completes cleanly!)
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"gen2_B"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"gen2_B","transcript":"打开备忘录"}"#)

        XCTAssertEqual(collector.completedEntries.count, 1)
        XCTAssertEqual(collector.completedEntries.first?.transcript, "打开备忘录")
    }

    /// P1 #3: Quarantined muted slots MUST be removed from the live unbound FIFO (`pendingCommitSlots`)
    /// so an un-echoed muted commit A never swallows a live utterance B's Final, while an already-echoed
    /// muted itemID is dropped cleanly by explicit `itemID` match in `suppressedItemIDs`.
    func testP1_3MutedUnechoedAndEchoedTentativeCommitsNeverPoisonLiveUtteranceBFIFO() async throws {
        let clock = JitterMockClock(start: 2200.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let client = try await makeReadyClient(
            config: EnvConfig(values: [:]),
            predictor: predictor,
            clock: clock,
            collector: collector
        )

        // Part A: Un-echoed muted tentative commit A -> NEVER echoes `committed` -> live B MUST succeed!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.outboundCommitCount, 1)
        // Mute BEFORE server echoes `input_audio_buffer.committed`
        try await client.clearAudioBuffer()
        let pendingAfterMuteA = await client.pendingASRCommits().count
        XCTAssertEqual(pendingAfterMuteA, 0, "Un-echoed muted commit must be evicted from live FIFO immediately")

        // Live utterance B commits cleanly at 400ms@0.95
        predictor.reset(responses: [0.95], fallback: 0.95, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"live_B1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"live_B1","transcript":"打开 Safari"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["打开 Safari"])

        // Part B: Already-echoed muted tentative commit A2 (`item_A2`) -> live B2 commits (unbound) ->
        // late `completed(item_A2)` MUST be dropped by explicit `suppressedItemIDs` without consuming B2!
        collector.reset()
        predictor.reset(responses: [], fallback: 0.10, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"muted_A2"}"#)
        try await client.clearAudioBuffer()

        predictor.reset(responses: [0.95], fallback: 0.95, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        // Late Final for muted_A2 arrives BEFORE live_B2 is even echoed!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"muted_A2","transcript":"静音幽灵"}"#)
        XCTAssertTrue(collector.completedEntries.isEmpty, "Late muted_A2 Final must be dropped via suppressedItemIDs")
        let pendingForB2 = await client.pendingASRCommits().count
        XCTAssertEqual(pendingForB2, 1, "Live B2 slot must remain untouched in pendingCommitSlots")

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"live_B2"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"live_B2","transcript":"打开终端"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["打开终端"])
    }

    /// P1 #4: Concurrent manual `flushTurnIfSpeaking()` arriving while hop-2's `appendAudioPCM16` is
    /// suspended in `sendAudioAppend` MUST serialize behind the hop-2 tentative commit so segment B is
    /// committed & merged alongside segment A (never stranded in the server audio buffer).
    func testP1_4ConcurrentManualFlushDuringHop2AppendSerializesWithoutStrandingSegB() async throws {
        let clock = JitterMockClock(start: 2300.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let armSuspendNextAppend = SharedLockedBox<Bool>(false)
        let appendSuspended = SharedLockedBox<Bool>(false)
        let appendCont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.append\"") && armSuspendNextAppend.value {
                    armSuspendNextAppend.mutate { $0 = false }
                    try await withCheckedThrowingContinuation { cont in
                        appendCont.mutate { $0 = cont }
                        appendSuspended.mutate { $0 = true }
                    }
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"p1_4"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"p1_4","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Hop 1: seg A speech + 960ms pause (tentative commit #1 at 800ms) -> seg B resumes at 960ms
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.outboundCommitCount, 1)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"hop_segA"}"#)

        // Seg B speech + 19 silence frames (760ms)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<19 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        // Frame 20 (800ms of seg B): triggers hop-2 tentative commit; suspend during its `sendAudioAppend`!
        armSuspendNextAppend.mutate { $0 = true }
        let hop2Task = Task {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        let suspendedInHop2 = await waitUntil(pollIntervalNs: 1_000_000) { appendSuspended.value }
        XCTAssertTrue(suspendedInHop2)

        // Fire concurrent manual `flushTurnIfSpeaking()` WHILE hop-2 is suspended in `sendAudioAppend`!
        let flushTask = Task {
            try await client.flushTurnIfSpeaking()
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        // Must NOT have prematurely promoted seg A alone while hop-2 is suspended!
        XCTAssertEqual(collector.speechStoppedCount, 0, "Manual flush must serialize behind hop-2 append+commit")

        // Resume hop-2's `sendAudioAppend` -> hop-2 commits seg B, then flush promotes [segA, segB] together!
        var contToResume: CheckedContinuation<Void, Error>?
        appendCont.mutate { contToResume = $0; $0 = nil }
        contToResume?.resume()
        await hop2Task.value
        try await flushTask.value

        XCTAssertEqual(collector.outboundCommitCount, 2, "Both seg A and seg B must be committed (zero stranded seg B)")
        XCTAssertEqual(collector.speechStoppedCount, 1)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"hop_segB"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"hop_segA","transcript":"第一段"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"hop_segB","transcript":"第二段"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["第一段第二段"])
    }

    /// P1 #5: Calling `clearAudioBuffer()` (e.g. on `toggleMute()`) during utterance B MUST cancel ONLY
    /// active utterance B and MUST preserve an already-promoted finalized utterance A awaiting its Final,
    /// whereas full teardown (`disconnect()`) cancels finalized chains with explicit `.speechDiscarded`.
    func testP1_5ClearAudioBufferDuringUtteranceBPreservesPromotedUtteranceAWhileDisconnectDiscardsAll() async throws {
        let clock = JitterMockClock(start: 2400.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let client = try await makeReadyClient(
            config: EnvConfig(values: [:]),
            predictor: predictor,
            clock: clock,
            collector: collector
        )

        // Utterance A: tentative at 800ms -> promoted at 1200ms (still awaiting cloud Final!)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<30 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"utt_A"}"#)
        XCTAssertEqual(collector.speechStoppedCount, 1)
        let uidA = collector.entries.compactMap { entry -> String? in
            if case .speechStopped = entry.event { return entry.telemetryUtteranceID }
            return nil
        }.first
        XCTAssertNotNil(uidA)

        // Utterance B starts speaking and reaches 800ms tentative commit, then user mutes (`clearAudioBuffer`)!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"utt_B"}"#)
        let uidB = collector.entries.reversed().compactMap { entry -> String? in
            if case .speechStarted = entry.event { return entry.telemetryUtteranceID }
            return nil
        }.first
        XCTAssertNotNil(uidB)
        XCTAssertNotEqual(uidA, uidB)

        try await client.clearAudioBuffer()

        // Only B should be discarded; A must remain intact in `pendingCommitSlots` and `continuationChains`!
        let discardedUIDs = collector.entries.compactMap { entry -> String? in
            if case .speechDiscarded(.cleared) = entry.event { return entry.telemetryUtteranceID }
            return nil
        }
        XCTAssertEqual(discardedUIDs, [uidB!])
        let pendingAfterMute = await client.pendingASRCommits()
        XCTAssertEqual(pendingAfterMute.map(\.itemID), ["utt_A"], "Promoted utterance A must survive clearAudioBuffer()")

        // Utterance B's late Final is dropped; Utterance A's Final delivers cleanly!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"utt_B","transcript":"已取消的B"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"utt_A","transcript":"打开计算器"}"#)
        XCTAssertEqual(collector.completedEntries.count, 1)
        XCTAssertEqual(collector.completedEntries.first?.transcript, "打开计算器")
        XCTAssertEqual(collector.completedEntries.first?.uid, uidA)

        // Now verify full teardown (`disconnect()`) DOES cancel an already-promoted finalized chain C with explicit `.speechDiscarded(.cleared)`!
        collector.reset()
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<30 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"utt_C"}"#)
        let uidC = collector.entries.compactMap { entry -> String? in
            if case .speechStopped = entry.event { return entry.telemetryUtteranceID }
            return nil
        }.first
        await client.disconnect()
        let teardownDiscards = collector.entries.compactMap { entry -> String? in
            if case .speechDiscarded(.cleared) = entry.event { return entry.telemetryUtteranceID }
            return nil
        }
        XCTAssertEqual(teardownDiscards, [uidC!], "Full disconnect() must explicitly discard cancelled finalized chains")
        let hasChainAfterDisconnect = await client.hasActiveContinuationStateForTesting()
        XCTAssertFalse(hasChainAfterDisconnect)
    }

    /// P2 #7 (TTFT-4): End-to-end `DesktopSession` + `ResponsesVoiceDirectTransport` with
    /// `SKYDIVE_SPECULATIVE_PARTIAL_ASR=1` enabled verifies:
    /// 1) Branch A (pre-arrived Final at 1200ms promotion) skips redundant speculative LLM launch and
    ///    dispatches exactly 1 formal request with clean `unactedVoiceBuffer`.
    /// 2) Branch B (960ms continuation pause with partials on both segments) launches TTFT-4 speculation
    ///    on the concatenated `"帮我打开 2048然后玩两轮"` partial at seg-2 stop and promotes cleanly on
    ///    matching Final without duplicate LLM calls or leaked holds.
    @MainActor
    func testDesktopSessionEndToEndWithSpeculativePartialASREnabled() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.pr-d.ttft4.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let envCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example.cognitiveservices.azure.com",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            "SKYDIVE_POINTER_MARKER": "0",
            "SKYDIVE_KV_WARMUP": "0",
        ])
        let clock = JitterMockClock(start: 3000.0)
        let collector = JitterEventCollector()
        // Turn 1 (Branch A): 10 holds -> 1200ms promote
        // Turn 2 (Branch B): 8 holds across 960ms pause -> seg2 commits at 400ms@0.95
        let predictor = JitterSequencePredictor(
            responses: [
                0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1,
                0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.006, 0.95,
            ],
            fallback: 0.95,
            inferenceMs: 6.0
        )
        let sttClient = try await makeReadyClient(
            config: envCfg,
            predictor: predictor,
            clock: clock,
            collector: collector
        )
        let responsesCapture = JitterResponsesCaptureBox()
        let responsesClient = ResponsesClient(
            config: envCfg,
            model: "gpt-4.1",
            instructions: "Test instructions",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test"] },
            streamExecutorOverride: { request in
                let rawBody = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                responsesCapture.record(rawBody)
                let sse = """
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_ttft4_\(responsesCapture.count)"}}

                event: response.output_text.delta
                data: {"type":"response.output_text.delta","delta":"stop\\n"}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_ttft4_\(responsesCapture.count)","status":"completed"}}

                """
                return ResponsesHTTPStreamResponse(
                    statusCode: 200,
                    chunks: AsyncThrowingStream { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                )
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: envCfg,
            telemetry: TelemetryLogger(enabledOverride: false),
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )
        let frame = try makeRetinaFrame()
        let state = AppState(userDefaults: defaults)
        let session = DesktopSession(
            state: state,
            config: envCfg,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: .init(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 902) },
                micPermission: { true },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        defer { session.stopAll(triggerConsolidation: false, playCue: false) }

        session.startVoiceSession()
        let voiceReady = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(voiceReady)
        try await transport.connectVoiceIfNeeded()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"ttft4_e2e"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"ttft4_e2e","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Scenario 1 (Branch A): partial streams during speech, Final arrives at 1000ms before 1200ms promote.
        // Fast-path passes empty stoppedPartial -> ZERO speculative request wasted, exactly 1 formal request!
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"ttft4_a","intermediate":"打开计"}"#)
        for _ in 0..<25 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 1000ms
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"ttft4_a"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"ttft4_a","transcript":"打开计算器"}"#)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(responsesCapture.count, 0, "Must not launch speculative or formal LLM before 1200ms promote")

        for _ in 0..<5 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 1200ms
        let doneA = await waitUntil { responsesCapture.count == 1 && state.phase == .listening }
        XCTAssertTrue(doneA)
        XCTAssertEqual(responsesCapture.count, 1, "Branch A pre-arrived Final must send exactly 1 request (no redundant speculation)")
        XCTAssertTrue(responsesCapture.values[0].contains("打开计算器"))
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)

        // Scenario 2 (Branch B): 960ms pause with partials on seg 1 & seg 2.
        // Seg 1 Final arrives at 900ms (held!); seg 2 streams partial "然后玩两轮" and commits at 400ms@0.95 ->
        // TTFT-4 speculates on merged "帮我打开 2048然后玩两轮" and promotes cleanly on matching seg 2 Final!
        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"ttft4_b1","intermediate":"帮我打开 2048"}"#)
        for _ in 0..<24 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"ttft4_b1"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"ttft4_b1","transcript":"帮我打开 2048"}"#)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(responsesCapture.count, 1, "Must not speculate or dispatch seg 1 during 960ms continuation pause")

        for _ in 0..<4 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.speechNear40ms) }
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"ttft4_b2","intermediate":"然后玩两轮"}"#)
        for _ in 0..<10 { clock.advance(ms: 40); await sttClient.appendAudioPCM16(Self.noiseFloor40ms) } // 400ms@0.95 -> seg 2 commit
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"ttft4_b2"}"#)

        // Seg 2 Final arrives -> single-track TranscriptFeed commits merged command cleanly with 1 formal LLM request!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"ttft4_b2","transcript":"然后玩两轮"}"#)
        let doneB = await waitUntil { responsesCapture.count == 2 && state.phase == .listening }
        XCTAssertTrue(doneB)
        XCTAssertEqual(responsesCapture.count, 2, "Single-track Final must dispatch exactly one LLM request without speculative duplication")
        XCTAssertTrue(responsesCapture.values[1].contains("帮我打开 2048"))
        XCTAssertTrue(responsesCapture.values[1].contains("然后玩两轮"))
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertEqual(session.activeVoiceHoldCountForTesting, 0)
    }

    // MARK: - 7. Round-2 Adversarial Delta Negative-Control Regressions

    /// R2 #1 (Codex #3): When an unacknowledged muted tentative commit A (`boundItemID == nil`) is
    /// followed by live utterance B (also unbound before server ACK), a delayed `completed(item_A)`
    /// arriving BEFORE B's `committed(item_B)` must NEVER claim B's slot or emit A's transcript;
    /// B must still receive its own `committed(item_B)` + `completed(item_B)`.
    func testR2_1UnacknowledgedMutedADelayedFinalBeforeUtteranceBACKNeverPoisonsB() async throws {
        let clock = JitterMockClock(start: 3100.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let client = try await makeReadyClient(
            config: EnvConfig(values: [:]),
            predictor: predictor,
            clock: clock,
            collector: collector
        )

        // Utterance A commits tentatively at 800ms; server has NOT echoed `committed` (`boundItemID == nil`).
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.outboundCommitCount, 1)

        // User mutes before server echoes `committed` for A -> taints this generation's unbound FIFO.
        try await client.clearAudioBuffer()
        let pendingAfterMute = await client.pendingASRCommits().count
        XCTAssertEqual(pendingAfterMute, 0)

        // User unmutes and speaks live utterance B (400ms@0.96 -> commits, slotB currently unbound).
        predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.outboundCommitCount, 2, "Utterance B must actually commit")
        let pendingBeforeDelayedA = await client.pendingASRCommits().count
        XCTAssertEqual(pendingBeforeDelayedA, 1)

        // ATTACK: Delayed Final for unacknowledged muted A arrives BEFORE B's `committed(item_B)`!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"delayed_A","transcript":"静音前的幽灵A"}"#)
        XCTAssertTrue(collector.completedEntries.isEmpty, "Delayed Final from unacknowledged muted A must NEVER emit or claim B's slot")
        let pendingAfterDelayedA = await client.pendingASRCommits().count
        XCTAssertEqual(pendingAfterDelayedA, 1, "B's unbound slot must remain intact in pendingCommitSlots")

        // Now B's ACK + Final arrive -> exact bound-itemID correlation delivers B cleanly!
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"live_B"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"live_B","transcript":"打开 Safari"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["打开 Safari"])
        let pendingEnd = await client.pendingASRCommits().count
        let hasChainEnd = await client.hasActiveContinuationStateForTesting()
        XCTAssertEqual(pendingEnd, 0)
        XCTAssertFalse(hasChainEnd)
    }

    /// R2 #2 (Codex #4): Manual `flushTurnIfSpeaking()` and `commitAudioBuffer()` waiters that parked
    /// behind an in-flight outbound VAD send MUST snapshot `(connectionGeneration, audioBufferClearEpoch,
    /// turnOperationGeneration)` and abort cleanly if clear or reconnect intervened, never terminating B.
    func testR2_2StaleManualFlushAndCommitWaitersAbortAfterClearOrReconnectWithoutTerminatingB() async throws {
        // Subtest A: Clear intervenes while manual `flushTurnIfSpeaking()` is parked on A's suspended append.
        do {
            let clock = JitterMockClock(start: 3200.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
            let suspendFirstAppend = SharedLockedBox<Bool>(true)
            let firstAppendEntered = SharedLockedBox<Bool>(false)
            let firstAppendCont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

            let client = AzureTranscriptionClient(
                config: EnvConfig(values: [:]),
                configuration: AzureTranscriptionConfiguration(
                    model: .streamingASR,
                    turnDetectionMode: .clientEnergyVAD,
                    vadConfiguration: .default,
                    endpoint: "https://example.cognitiveservices.azure.com",
                    idleDormancySeconds: 0,
                    commitFinalTimeoutSeconds: 3.0
                ),
                outboundSenderOverride: { raw in
                    collector.recordOutboundJSON(raw)
                    if raw.contains("\"input_audio_buffer.append\"") && suspendFirstAppend.value {
                        suspendFirstAppend.mutate { $0 = false }
                        try await withCheckedThrowingContinuation { cont in
                            firstAppendCont.mutate { $0 = cont }
                            firstAppendEntered.mutate { $0 = true }
                        }
                    }
                },
                turnPredictor: predictor,
                useDefaultTurnPredictor: false,
                speechDetector: nil,
                useDefaultSpeechDetector: false,
                telemetry: TelemetryLogger(enabledOverride: false),
                nowProvider: { clock.now }
            )
            await client.setContextualEventHandler { event, uid in
                collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
            }
            try await client.connect()
            await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"r2_2a"}}"#)
            await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"r2_2a","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

            // Frame 1 (onset frame 1 -> pending), Frame 2 triggers didStartSpeech and suspends in sendAudioAppend!
            clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms)
            let uttATask = Task {
                clock.advance(ms: 40)
                await client.appendAudioPCM16(Self.speechNear40ms)
            }
            let suspendedA = await waitUntil(pollIntervalNs: 1_000_000) { firstAppendEntered.value }
            XCTAssertTrue(suspendedA)

            // Park a manual `flushTurnIfSpeaking()` waiter behind A's suspended send.
            let staleFlushTask = Task {
                try await client.flushTurnIfSpeaking()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)

            // Clear A (mute) -> wakes staleFlushTask with changed `audioBufferClearEpoch`, must abort!
            try await client.clearAudioBuffer()
            try await staleFlushTask.value

            // Resume A's old suspended send and start live utterance B.
            var contA: CheckedContinuation<Void, Error>?
            firstAppendCont.mutate { contA = $0; $0 = nil }
            contA?.resume()
            await uttATask.value

            predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
            XCTAssertEqual(collector.outboundCommitCount, 0, "Stale flush must NEVER commit younger utterance B prematurely")

            for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
            XCTAssertEqual(collector.outboundCommitCount, 1)
            await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"r2_2a_B"}"#)
            await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"r2_2a_B","transcript":"新话轮B"}"#)
            XCTAssertEqual(collector.completedEntries.map(\.transcript), ["新话轮B"])
        }

        // Subtest B: Reconnect intervenes while manual `commitAudioBuffer()` is parked on gen-1 append.
        do {
            let clock = JitterMockClock(start: 3300.0)
            let collector = JitterEventCollector()
            let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
            let suspendFirstAppend = SharedLockedBox<Bool>(true)
            let firstAppendEntered = SharedLockedBox<Bool>(false)
            let firstAppendCont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

            let client = AzureTranscriptionClient(
                config: EnvConfig(values: [:]),
                configuration: AzureTranscriptionConfiguration(
                    model: .streamingASR,
                    turnDetectionMode: .clientEnergyVAD,
                    vadConfiguration: .default,
                    endpoint: "https://example.cognitiveservices.azure.com",
                    idleDormancySeconds: 0,
                    commitFinalTimeoutSeconds: 3.0
                ),
                outboundSenderOverride: { raw in
                    collector.recordOutboundJSON(raw)
                    if raw.contains("\"input_audio_buffer.append\"") && suspendFirstAppend.value {
                        suspendFirstAppend.mutate { $0 = false }
                        try await withCheckedThrowingContinuation { cont in
                            firstAppendCont.mutate { $0 = cont }
                            firstAppendEntered.mutate { $0 = true }
                        }
                    }
                },
                turnPredictor: predictor,
                useDefaultTurnPredictor: false,
                speechDetector: nil,
                useDefaultSpeechDetector: false,
                telemetry: TelemetryLogger(enabledOverride: false),
                nowProvider: { clock.now }
            )
            await client.setContextualEventHandler { event, uid in
                collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
            }
            try await client.connect()
            await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"r2_2b_g1"}}"#)
            await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"r2_2b_g1","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

            clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms)
            let gen1Task = Task {
                clock.advance(ms: 40)
                await client.appendAudioPCM16(Self.speechNear40ms)
            }
            let suspendedGen1 = await waitUntil(pollIntervalNs: 1_000_000) { firstAppendEntered.value }
            XCTAssertTrue(suspendedGen1)

            let staleCommitTask = Task {
                try await client.commitAudioBuffer()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)

            // Reconnect into gen 2 -> wakes staleCommitTask with new `connectionGeneration` / `turnOperationGeneration`!
            try await client.connect()
            await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"r2_2b_g2"}}"#)
            await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"r2_2b_g2","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)
            try await staleCommitTask.value

            var contG1: CheckedContinuation<Void, Error>?
            firstAppendCont.mutate { contG1 = $0; $0 = nil }
            contG1?.resume()
            await gen1Task.value

            // Live utterance B on gen 2 must NOT have been committed by the stale gen-1 commit waiter!
            predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
            for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
            XCTAssertEqual(collector.outboundCommitCount, 0)
            for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
            XCTAssertEqual(collector.outboundCommitCount, 1)
            await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"r2_2b_B"}"#)
            await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"r2_2b_B","transcript":"重连后话轮B"}"#)
            XCTAssertEqual(collector.completedEntries.map(\.transcript), ["重连后话轮B"])
        }
    }

    /// R2 #3 (Codex #5 + Claude P1-C): When utterance A is in `.promotingAfterNoiseClear` (suspended on
    /// seg-2 noise `clear`) and utterance B has already started as an active `.tentativeGuarded` chain,
    /// muting (`clearAudioBuffer()`) MUST cancel active B (never matching only A via `firstIndex`!) while
    /// preserving promoting A, so B cannot leak into post-unmute utterance C.
    func testR2_3PromotingAAndActiveBCoexistingOnMuteCancelsBWithoutLeakingIntoC() async throws {
        let clock = JitterMockClock(start: 3400.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let clearCallCount = SharedLockedBox<Int>(0)
        let clearAEntered = SharedLockedBox<Bool>(false)
        let clearACont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.clear\"") {
                    var n = 0
                    clearCallCount.mutate { $0 += 1; n = $0 }
                    if n == 1 {
                        // Suspend ONLY A's noise-burst `clear`, let B's mute `clear` run immediately!
                        try await withCheckedThrowingContinuation { cont in
                            clearACont.mutate { $0 = cont }
                            clearAEntered.mutate { $0 = true }
                        }
                    }
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"r2_3"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"r2_3","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Utterance A: 800ms tentative commit -> 40ms noise burst at 960ms -> 600ms silence suspends on clear #1 (A is `.promotingAfterNoiseClear`)!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"coexist_A"}"#)
        clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms)
        for _ in 0..<14 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        let clearATask = Task {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        let suspendedA = await waitUntil(pollIntervalNs: 1_000_000) { clearAEntered.value }
        XCTAssertTrue(suspendedA)
        let uidA = collector.entries.first(where: { if case .speechStarted = $0.event { return true }; return false })?.telemetryUtteranceID

        // While A is `.promotingAfterNoiseClear`, utterance B starts and reaches 800ms tentative commit!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"coexist_B"}"#)
        let uidB = collector.entries.reversed().first(where: { if case .speechStarted = $0.event { return true }; return false })?.telemetryUtteranceID
        XCTAssertNotNil(uidA)
        XCTAssertNotNil(uidB)
        XCTAssertNotEqual(uidA, uidB)

        // Mute (`clearAudioBuffer`) while `[A (.promotingAfterNoiseClear), B (.tentativeGuarded)]` coexist!
        try await client.clearAudioBuffer()

        // B MUST be cancelled with `.speechDiscarded(.cleared)`, while A MUST remain intact!
        let discardedUIDs = collector.entries.compactMap { entry -> String? in
            if case .speechDiscarded(.cleared) = entry.event { return entry.telemetryUtteranceID }
            return nil
        }
        XCTAssertEqual(discardedUIDs, [uidB!], "Mute must cancel active B without touching promoting A")

        // Resume A's clear and deliver both A's Final and late muted B's Final: A delivers, B is dropped!
        var contToResume: CheckedContinuation<Void, Error>?
        clearACont.mutate { contToResume = $0; $0 = nil }
        contToResume?.resume()
        await clearATask.value

        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"coexist_B","transcript":"静音掉的B"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"coexist_A","transcript":"保留的A"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["保留的A"])

        // Post-unmute utterance C must dispatch cleanly with ZERO leakage from cancelled B!
        predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"coexist_C"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"coexist_C","transcript":"全新的C"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["保留的A", "全新的C"])
    }

    /// R2 #4 (Claude P1-D): If a pre-registered tentative segment suspends inside `sendAudioAppend`,
    /// gets auto-promoted to `.finalized` during suspension, and then hits an `audioBufferClearEpoch`
    /// mismatch before `sendCommit` can run, the `defer` guard MUST resolve that uncommitted token to
    /// `.failed` so the finalized chain converges cleanly with ZERO permanently-pending orphan segment.
    func testR2_4PreRegisteredTentativeSegmentAutoPromotedAndClearEpochAbortedConvergesCleanly() async throws {
        let clock = JitterMockClock(start: 3500.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let armSuspendHop2Append = SharedLockedBox<Bool>(false)
        let hop2Suspended = SharedLockedBox<Bool>(false)
        let hop2Cont = SharedLockedBox<CheckedContinuation<Void, Error>?>(nil)

        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .default,
                endpoint: "https://example.cognitiveservices.azure.com",
                idleDormancySeconds: 0,
                commitFinalTimeoutSeconds: 3.0
            ),
            outboundSenderOverride: { raw in
                collector.recordOutboundJSON(raw)
                if raw.contains("\"input_audio_buffer.append\"") && armSuspendHop2Append.value {
                    armSuspendHop2Append.mutate { $0 = false }
                    try await withCheckedThrowingContinuation { cont in
                        hop2Cont.mutate { $0 = cont }
                        hop2Suspended.mutate { $0 = true }
                    }
                }
            },
            turnPredictor: predictor,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false),
            nowProvider: { clock.now }
        )
        await client.setContextualEventHandler { event, uid in
            collector.recordEvent(event, telemetryUtteranceID: uid, at: clock.now)
        }
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"r2_4"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"r2_4","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        // Hop 1: seg 1 commits at 800ms and completes immediately (stored as `.ready` in chain)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<24 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) } // 960ms
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"r2_4_seg1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"r2_4_seg1","transcript":"第一段"}"#)

        // Seg 2 resumes + 19 silence frames (760ms)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<19 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }

        // Frame 20 (800ms): pre-registers token2 into chain and suspends inside `sendAudioAppend`!
        armSuspendHop2Append.mutate { $0 = true }
        let hop2Task = Task {
            clock.advance(ms: 40)
            await client.appendAudioPCM16(Self.noiseFloor40ms)
        }
        let suspended = await waitUntil(pollIntervalNs: 1_000_000) { hop2Suspended.value }
        XCTAssertTrue(suspended)

        // While suspended: reentrant silence frames 21..30 (840..1200ms) auto-promote chain to `.finalized`,
        // AND then `clearAudioBuffer()` bumps `audioBufferClearEpoch` (preserving `.finalized` chain)!
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.speechStoppedCount, 1, "Chain auto-promoted at 1200ms while hop-2 append suspended")
        try await client.clearAudioBuffer()

        // Resume hop-2's suspended `sendAudioAppend` -> hits `audioBufferClearEpoch` mismatch before `sendCommit` ->
        // `defer` MUST resolve uncommitted token2 to `.failed` so the finalized chain converges cleanly!
        var contToResume: CheckedContinuation<Void, Error>?
        hop2Cont.mutate { contToResume = $0; $0 = nil }
        contToResume?.resume()
        await hop2Task.value

        let hasChainAfter = await client.hasActiveContinuationStateForTesting()
        let pendingAfter = await client.pendingASRCommits().count
        XCTAssertFalse(hasChainAfter, "Finalized chain must converge cleanly with ZERO permanently-pending orphan segment")
        XCTAssertEqual(pendingAfter, 0)
        XCTAssertTrue(collector.discardedReasons.contains(.serverError), "Uncommitted pre-registered segment abort must fail closed")
    }

    /// R2 #5 (Final P1 — Sequence-ordered unbound fallback): When older promoted utterance A
    /// (`commitSequence = 1`, `boundItemID == nil`) was committed BEFORE younger active utterance B
    /// (`commitSequence = 2`, `boundItemID == nil`) was muted, A's legitimate Final arriving before A's
    /// ACK MUST still deliver to A (because `1 < 2`), while a delayed Final for muted B arriving before
    /// even younger utterance C's (`commitSequence = 3`) ACK MUST be dropped cleanly (`3 >= 2`).
    func testR2_5PromotedOlderUnboundASurvivesMuteOfYoungerUnboundBAndStillBlocksMutedBFromPoisoningC() async throws {
        let clock = JitterMockClock(start: 3600.0)
        let collector = JitterEventCollector()
        let predictor = JitterSequencePredictor(responses: [], fallback: 0.10, inferenceMs: 5.0)
        let client = try await makeReadyClient(
            config: EnvConfig(values: [:]),
            predictor: predictor,
            clock: clock,
            collector: collector
        )

        // Utterance A (seq 1): tentative commit at 800ms -> promoted at 1200ms, server has NOT sent `committed(item_A)` yet!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<30 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        XCTAssertEqual(collector.speechStoppedCount, 1)
        let uidA = collector.entries.first(where: { if case .speechStopped = $0.event { return true }; return false })?.telemetryUtteranceID
        XCTAssertNotNil(uidA)

        // Younger utterance B (seq 2): tentative commit at 800ms (also `boundItemID == nil`), then user mutes!
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<20 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        try await client.clearAudioBuffer()

        // Utterance A's legitimate Final arrives BEFORE any `committed(item_A)` ACK: MUST deliver cleanly to A (`seq 1 < seq 2`)!
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"pre_ack_A","transcript":"打开计算器"}"#)
        XCTAssertEqual(collector.completedEntries.count, 1, "Older pre-suppression promoted A must NOT be dropped by younger muted B")
        XCTAssertEqual(collector.completedEntries.first?.transcript, "打开计算器")
        XCTAssertEqual(collector.completedEntries.first?.uid, uidA)

        // Even younger utterance C (seq 3): commits cleanly (`boundItemID == nil`), then delayed Final for muted B arrives before C's ACK!
        predictor.reset(responses: [0.96], fallback: 0.96, inferenceMs: 5.0)
        for _ in 0..<4 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.speechNear40ms) }
        for _ in 0..<10 { clock.advance(ms: 40); await client.appendAudioPCM16(Self.noiseFloor40ms) }
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"delayed_B","transcript":"静音前的B"}"#)
        XCTAssertEqual(collector.completedEntries.count, 1, "Delayed Final for muted B must still be blocked from claiming younger C (seq 3 >= seq 2)")

        // C's ACK + Final arrive -> C delivers cleanly!
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"live_C"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"live_C","transcript":"打开日历"}"#)
        XCTAssertEqual(collector.completedEntries.map(\.transcript), ["打开计算器", "打开日历"])
        let pendingEnd = await client.pendingASRCommits().count
        let hasChainEnd = await client.hasActiveContinuationStateForTesting()
        XCTAssertEqual(pendingEnd, 0)
        XCTAssertFalse(hasChainEnd)
    }
}
