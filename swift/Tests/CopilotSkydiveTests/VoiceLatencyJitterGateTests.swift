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
        var standard480LatenciesMs: [Double] = []
        var guardFlipLatenciesMs: [Double] = []
        var maxSilenceTentativeFastLatenciesMs: [Double] = []
        var maxSilenceTentativeSlowLatenciesMs: [Double] = []
        var maxSilenceDisabledControlLatenciesMs: [Double] = []
        var continuationMergeLatenciesMs: [Double] = []

        // Shared silent telemetry so 500 trials allocate zero redundant queues and produce unique utterance IDs.
        let silentTelemetry = TelemetryLogger(enabledOverride: false)

        // Shared isolated DesktopSession for Profile 7 (active-turn steering/brake during tentative window)
        // and Profile 8 (active-turn ASR failure/timeout during tentative window).
        _ = NSApplication.shared
        let sharedFrame = try makeRetinaFrame()

        // --- Profile 1: 400ms@0.91 clear endings (PR-B early stepped untouched) ---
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
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let inferMs = rng.nextDouble(in: 4.0...12.0)
                let asrMs = rng.nextDouble(in: 280.0...480.0)
                let speechFrames = rng.nextInt(in: 4...8)
                predictor.reset(responses: [rng.nextDouble(in: 0.92...0.99)], inferenceMs: inferMs)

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
                early400LatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative {
                    leakedHoldsPermitsOrTimers += 1
                }
            }
        }

        // --- Profile 2: 480ms@0.50 standard endings (PR-B standard probe untouched) ---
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
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let inferMs = rng.nextDouble(in: 4.0...12.0)
                let asrMs = rng.nextDouble(in: 280.0...480.0)
                let speechFrames = rng.nextInt(in: 4...8)
                predictor.reset(
                    responses: [rng.nextDouble(in: 0.60...0.88), rng.nextDouble(in: 0.55...0.89)],
                    inferenceMs: inferMs
                )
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
                standard480LatenciesMs.append((finals[0].timestamp - lastVoicedAt) * 1000.0)

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                if pendingCount != 0 || hasChain { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 3: 800..1200ms Smart-Turn flip (tentative at 800ms -> flip >= 0.50 at 880/960/1040/1120ms) ---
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
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let inferMs = rng.nextDouble(in: 5.0...13.0)
                let asrMs = rng.nextDouble(in: 300.0...520.0)
                let flipIndex = rng.nextInt(in: 0...3) // 0->880ms, 1->960ms, 2->1040ms, 3->1120ms
                var probs: [Double?] = (0..<(6 + flipIndex)).map { _ in rng.nextDouble(in: 0.05...0.40) }
                probs.append(rng.nextDouble(in: 0.55...0.95))
                predictor.reset(responses: probs, fallback: 0.10, inferenceMs: inferMs)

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

                let pendingCount = await client.pendingASRCommits().count
                let hasChain = await client.hasActiveContinuationStateForTesting()
                let vadTentative = await client.isVADTentativeCommitActiveForTesting()
                if pendingCount != 0 || hasChain || vadTentative { leakedHoldsPermitsOrTimers += 1 }
            }
        }

        // --- Profile 4: Full 1200ms max-silence hesitation, ASR Final arrives BEFORE 1200ms promotion ---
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
            for run in 0..<runsPerProfile {
                trialsExecuted += 1
                collector.reset()
                let asrMs = rng.nextDouble(in: 240.0...380.0) // arrives at 1040..1180ms (< 1200ms!)
                predictor.reset(responses: [], fallback: rng.nextDouble(in: 0.01...0.35), inferenceMs: 7.0)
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
            let session = DesktopSession(
                state: state,
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"]),
                realtime: mockTransport,
                telemetry: silentTelemetry,
                environment: .init(
                    captureFrame: { _ in sharedFrame },
                    frontmostAppProvider: { AppIdentity(name: "Editor", bundleID: "test.editor", pid: 700) },
                    textAction: { _ in (true, nil) },
                    postActionSleep: { _ in }
                )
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
                session.dispatchEventForTesting(.assistantTextDelta("text \"draft\"\n"))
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
                config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"]),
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

        // --- Aggregate Quantitative Jitter Gate Assertions ---
        let wallElapsedSeconds = ProcessInfo.processInfo.systemUptime - wallStart

        // Compare `max_silence`-bound turns (Tentative 800ms vs Disabled 0ms control)
        let tentativeMaxSilenceAll = maxSilenceTentativeFastLatenciesMs + maxSilenceTentativeSlowLatenciesMs
        let tentativeSlowP50 = Self.percentile(maxSilenceTentativeSlowLatenciesMs, 50)
        let tentativeSlowP90 = Self.percentile(maxSilenceTentativeSlowLatenciesMs, 90)
        let tentativeAllP50 = Self.percentile(tentativeMaxSilenceAll, 50)
        let tentativeAllP90 = Self.percentile(tentativeMaxSilenceAll, 90)
        let controlP50 = Self.percentile(maxSilenceDisabledControlLatenciesMs, 50)
        let controlP90 = Self.percentile(maxSilenceDisabledControlLatenciesMs, 90)

        let p90ImprovementMatchedMs = controlP90 - tentativeSlowP90
        let p90ImprovementAllMs = controlP90 - tentativeAllP90
        let tentativeSpreadMs = tentativeSlowP90 - tentativeSlowP50
        let controlSpreadMs = controlP90 - controlP50

        // Mixed session-wide tail spread across endpointed profiles (P1 + P2 + P3 + P4 + P5) vs
        // hypothetical disabled baseline (+400ms on P4 & P5 and +~200ms on P3)
        let tentativeSessionAll = early400LatenciesMs + standard480LatenciesMs + guardFlipLatenciesMs + maxSilenceTentativeFastLatenciesMs + maxSilenceTentativeSlowLatenciesMs
        let controlSessionAll = early400LatenciesMs + standard480LatenciesMs
            + guardFlipLatenciesMs.map { $0 + 200.0 }
            + maxSilenceTentativeFastLatenciesMs.map { $0 + 300.0 }
            + maxSilenceDisabledControlLatenciesMs
        let tentativeSessionSpread = Self.percentile(tentativeSessionAll, 90) - Self.percentile(tentativeSessionAll, 50)
        let controlSessionSpread = Self.percentile(controlSessionAll, 90) - Self.percentile(controlSessionAll, 50)

        print("""
        [VoiceLatencyJitterGate 10x50 Summary] trials=\(trialsExecuted) wall=\(String(format: "%.2f", wallElapsedSeconds))s
          max_silence (matched ASR): tentative P50=\(String(format: "%.1f", tentativeSlowP50))ms P90=\(String(format: "%.1f", tentativeSlowP90))ms (P90-P50=\(String(format: "%.1f", tentativeSpreadMs))ms)
          max_silence (all fast+slow): tentative P50=\(String(format: "%.1f", tentativeAllP50))ms P90=\(String(format: "%.1f", tentativeAllP90))ms
          max_silence (control=0):   control   P50=\(String(format: "%.1f", controlP50))ms P90=\(String(format: "%.1f", controlP90))ms (P90-P50=\(String(format: "%.1f", controlSpreadMs))ms)
          P90 improvement (matched)=\(String(format: "%.1f", p90ImprovementMatchedMs))ms, (all)=\(String(format: "%.1f", p90ImprovementAllMs))ms
          session-wide (P90-P50) spread: tentative=\(String(format: "%.1f", tentativeSessionSpread))ms vs control=\(String(format: "%.1f", controlSessionSpread))ms
          guardFlip P90=\(String(format: "%.1f", Self.percentile(guardFlipLatenciesMs, 90)))ms, early400 P50=\(String(format: "%.1f", Self.percentile(early400LatenciesMs, 50)))ms, std480 P50=\(String(format: "%.1f", Self.percentile(standard480LatenciesMs, 50)))ms
        """)

        XCTAssertEqual(trialsExecuted, 500, "Must execute exactly 10 profiles x 50 runs = 500 trials")
        XCTAssertEqual(prematureDispatchesDuringContinuation, 0, "Gate: 0 premature desktop dispatches during any 800..1200ms continuation pause")
        XCTAssertEqual(droppedOrDuplicatedContinuationSegments, 0, "Gate: 0 dropped or duplicated segments on continuation merge")
        XCTAssertEqual(duplicateServerCommitsOnPromotion, 0, "Gate: 0 duplicate server commits on promotion")
        XCTAssertEqual(farFieldFalseCommits, 0, "Gate: 0 far-field false commits")
        XCTAssertEqual(leakedHoldsPermitsOrTimers, 0, "Gate: 0 leaked holds/permits/timers/tentative state across all 500 trials")
        XCTAssertGreaterThanOrEqual(p90ImprovementMatchedMs, 300.0, "Gate: >= 300ms P90 improvement on matched max_silence-bound turns")
        XCTAssertGreaterThanOrEqual(p90ImprovementAllMs, 300.0, "Gate: >= 300ms P90 improvement across all max_silence-bound turns")
        XCTAssertLessThan(tentativeSessionSpread, controlSessionSpread - 150.0, "Gate: measurable (P90 - P50) tail-latency jitter reduction")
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
}
