import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles

private final class TTFT4LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class TTFT4FakeClock: @unchecked Sendable {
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

private actor TTFT4ControlledStreamHandle {
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private(set) var terminated = false
    private var terminatedWaiter: CheckedContinuation<Void, Never>?

    func attach(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func yieldSSE(_ text: String) {
        continuation?.yield(Data(text.utf8))
    }

    func finish() {
        continuation?.finish()
    }

    func markTerminated() {
        terminated = true
        if let waiter = terminatedWaiter {
            terminatedWaiter = nil
            waiter.resume()
        }
    }

    func waitForTermination(timeoutSeconds: TimeInterval = 2.0) async -> Bool {
        if terminated { return true }
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            if terminated { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return terminated
    }
}

private actor TTFT4StreamRecorder {
    private(set) var requests: [URLRequest] = []
    private(set) var handles: [TTFT4ControlledStreamHandle] = []

    func record(request: URLRequest, handle: TTFT4ControlledStreamHandle) {
        requests.append(request)
        handles.append(handle)
    }

    func requestCount() -> Int { requests.count }

    func handle(at index: Int) -> TTFT4ControlledStreamHandle? {
        guard index >= 0 && index < handles.count else { return nil }
        return handles[index]
    }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { req in
            let body = try XCTUnwrap(req.httpBody)
            let obj = try JSONSerialization.jsonObject(with: body, options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }
}

private final class TTFT4StubSpeechDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "ttft4_stub_silero_vad"
    private let lock = NSLock()
    private var probabilities: [Float]

    init(probabilities: [Float]) {
        self.probabilities = probabilities
    }

    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.lock()
        defer { lock.unlock() }
        let prob = probabilities.isEmpty ? 0.0 : probabilities.removeFirst()
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(
            probability: prob,
            isSpeech: prob >= threshold,
            inferenceMs: 0.2,
            detectorName: name
        )
    }

    func reset() {}
}

private actor TTFT4SimpleMockTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var sentTexts: [String] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
    func resetConversation(rotateCacheKey: Bool) async {}
}

// MARK: - TTFT4SpeculativePartialASRTests

final class TTFT4SpeculativePartialASRTests: XCTestCase {

    // MARK: - Fixture Helpers

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.ttft4.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSolidFrame(
        displayID: CGDirectDisplayID = 401,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440),
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        luminance: CGFloat = 0.20
    ) throws -> CapturedFrame {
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
        ctx.setFillColor(red: luminance, green: luminance, blue: luminance, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: screenRect.minX,
            originY: screenRect.minY,
            screenWidth: screenRect.width,
            screenHeight: screenRect.height,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 48, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeTelemetryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ttft4-speculative-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
    }

    private func makeSinePCM16(durationMs: Int, sampleRate: Int = 24_000, targetRMS: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let peakAmplitude = min(1.0, max(0.0, targetRMS * sqrt(2.0)))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 300.0 * Double(i) / Double(sampleRate)
            let value = peakAmplitude * sin(phase)
            let sample = Int16(clamping: Int((value * 32768.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func sseCompletedPayload(
        responseID: String,
        deltas: [String],
        incomplete: Bool = false,
        inputTokens: Int = 1200,
        outputTokens: Int = 12,
        cachedTokens: Int = 900
    ) -> String {
        var out = "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}\n\n"
        for delta in deltas {
            let escaped = delta
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            out += "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(escaped)\"}\n\n"
        }
        let status = incomplete ? "incomplete" : "completed"
        let eventName = incomplete ? "response.incomplete" : "response.completed"
        out += "event: \(eventName)\ndata: {\"type\":\"\(eventName)\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"\(status)\",\"usage\":{\"input_tokens\":\(inputTokens),\"output_tokens\":\(outputTokens),\"input_tokens_details\":{\"cached_tokens\":\(cachedTokens)},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n"
        out += "data: [DONE]\n\n"
        return out
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollIntervalNs: UInt64 = 10_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return await condition()
    }

    private func makeTestEnvConfig(speculativeFlag: String? = nil) -> EnvConfig {
        var values: [String: String] = [
            "AZURE_OPENAI_ENDPOINT": "https://ttft4-test.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS": "0.015",
        ]
        if let speculativeFlag {
            values["SKYDIVE_SPECULATIVE_PARTIAL_ASR"] = speculativeFlag
        }
        return EnvConfig(values: values)
    }

    // MARK: - 1. Speculative HIT (Live Streaming + Promotion + Post-Promote Live Delta + Exact Telemetry)

    @MainActor
    func testSpeculativeHitBuffersBeforeFinalPromotesAtomicallyCommitsOnceAndReplaysLiveStream() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let clock = TTFT4FakeClock(start: 1000.0)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401, screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440))

        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-hit-stream",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: request, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let movedCount = TTFT4LockedBox(0)
        let clickedCount = TTFT4LockedBox(0)
        let frontApp = AppIdentity(name: "TestApp", bundleID: "com.example.testapp", pid: 4201)
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { frontApp },
            clickAction: { _, _, _, _ in clickedCount.value += 1 },
            moveAction: { _ in movedCount.value += 1 },
            postActionSleep: { _ in }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: env
        )
        session.monotonicNowProvider = { clock.now }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Establish Turn 1 so we also verify `previous_response_id` delta chain preservation!
        session.submitTextPrompt("初始测试")
        let turn1Started = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(turn1Started)
        let rawTurn1Handle = await recorder.handle(at: 0)
        let turn1Handle = try XCTUnwrap(rawTurn1Handle)
        await turn1Handle.yieldSSE(sseCompletedPayload(
            responseID: "resp_turn_1",
            deltas: ["ink text1 white 24 400,200:就绪\n"],
            inputTokens: 1500,
            outputTokens: 8,
            cachedTokens: 0
        ))
        await turn1Handle.finish()

        let turn1Done = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return !session.isCommandRunnerActive
                && state.phase == .idle
                && rid == "resp_turn_1"
        }
        XCTAssertTrue(turn1Done)
        let windowCountAfterTurn1 = await responsesClient.conversationSnapshot().items.count
        XCTAssertEqual(windowCountAfterTurn1, 2)
        let syncedAfterTurn1 = await responsesClient.currentSyncedItemCount()
        XCTAssertEqual(syncedAfterTurn1, 2)

        // Activate voice mode and speak utterance -> speechStopped triggers isolated speculative request.
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("帮我点一下中间", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)

        let specStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(specStarted, "speechStopped with non-empty partial must launch isolated speculative request")
        let rawSpecHandle = await recorder.handle(at: 1)
        let specHandle = try XCTUnwrap(rawSpecHandle)

        // Verify speculative request inherited previous_response_id chain from Turn 1 without mutating formal state.
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_turn_1")

        // Stream SSE response.created + command deltas while STILL awaiting Final verification!
        await specHandle.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_2\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"move 400,300\\n\"}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\\n\"}\n\n"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)

        // STRICT ISOLATION INVARIANTS before Final arrives:
        XCTAssertEqual(movedCount.value, 0, "Zero external actions may execute before Final verification")
        XCTAssertEqual(clickedCount.value, 0, "Zero clicks may execute before Final verification")
        let windowBeforeFinal = await responsesClient.conversationSnapshot().items.count
        let ridBeforeFinal = await responsesClient.currentServerResponseID()
        let syncedBeforeFinal = await responsesClient.currentSyncedItemCount()
        let committedBeforeFinal = await responsesClient.currentCommittedItemCount()
        let usageBeforeFinal = await responsesClient.currentUsageSummary().responseCount
        XCTAssertEqual(windowBeforeFinal, 2, "Unpromoted speculative must NEVER mutate conversationWindow")
        XCTAssertEqual(ridBeforeFinal, "resp_turn_1", "Unpromoted speculative must NEVER mutate lastServerResponseID")
        XCTAssertEqual(syncedBeforeFinal, 2, "Unpromoted speculative must NEVER mutate syncedItemCount")
        XCTAssertEqual(committedBeforeFinal, 2, "Unpromoted speculative must NEVER mutate committedItemCount")
        XCTAssertEqual(usageBeforeFinal, 1, "Unpromoted speculative must NEVER mutate usageTotals")

        // Advance monotonic clock 240ms and deliver matching Final (with trailing punctuation normalized away).
        clock.advance(ms: 240.0)
        session.dispatchEventForTesting(.userTranscript("帮我点一下中间。", isFinal: true))

        // Buffered commands execute immediately upon promotion!
        let bufferedExecuted = await waitUntil {
            movedCount.value == 1 && clickedCount.value == 1
        }
        XCTAssertTrue(bufferedExecuted, "Promoted speculative deltas must replay and execute commands immediately")

        // Now deliver a LIVE post-promote delta + response.completed on the same adopted stream!
        await specHandle.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ink text1 white 24 500,300:已点击\\nstop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_spec_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1600,\"output_tokens\":20,\"input_tokens_details\":{\"cached_tokens\":1400},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
            "data: [DONE]\n\n"
        )
        await specHandle.finish()

        let promotedTurnDone = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return !session.isCommandRunnerActive
                && state.phase == .listening
                && state.floatingLabels.contains(where: { $0.text == "已点击" && !$0.isStreaming })
                && rid == "resp_spec_2"
        }
        XCTAssertTrue(promotedTurnDone, "Live post-promote deltas and completion must finish cleanly")

        // Exact request count: still 2 (Turn 1 + Speculative Turn 2 — zero redundant fallback call).
        let finalRequestCount = await recorder.requestCount()
        XCTAssertEqual(finalRequestCount, 2)

        // Conversation window committed ONCE (Turn 1 user+assistant + Turn 2 user+assistant = 4 items).
        let finalWindowCount = await responsesClient.conversationSnapshot().items.count
        let finalSynced = await responsesClient.currentSyncedItemCount()
        let finalCommitted = await responsesClient.currentCommittedItemCount()
        let finalUsageCount = await responsesClient.currentUsageSummary().responseCount
        XCTAssertEqual(finalWindowCount, 4)
        XCTAssertEqual(finalSynced, 4)
        XCTAssertEqual(finalCommitted, 4)
        XCTAssertEqual(finalUsageCount, 2)

        // Verify telemetry `"speculative.outcome"` recorded hit: true, saved_ms >= 200, buffered_chars > 0.
        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, true)
        XCTAssertGreaterThanOrEqual((outcome["saved_ms"] as? NSNumber)?.doubleValue ?? 0.0, 200.0)
        XCTAssertGreaterThan((outcome["buffered_chars"] as? NSNumber)?.intValue ?? 0, 0)
    }

    @MainActor
    func testSpeculativeHitAlreadyCompletedBeforeFinalFinalizesImmediately() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let clock = TTFT4FakeClock(start: 2000.0)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)

        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-hit-precompleted",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: request, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.example.app", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { clock.now }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("你好", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)

        let specLaunched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specLaunched)
        let rawSpecHandle = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpecHandle)

        // Complete the ENTIRE speculative response BEFORE Final arrives!
        await specHandle.yieldSSE(sseCompletedPayload(
            responseID: "resp_spec_done_early",
            deltas: ["ink text1 white 24 400,200:早完成回复\n"]
        ))
        await specHandle.finish()
        try? await Task.sleep(nanoseconds: 60_000_000)

        // Still strictly isolated before Final!
        XCTAssertTrue(state.floatingLabels.isEmpty)
        let windowBefore = await responsesClient.conversationSnapshot().items.count
        let ridBefore = await responsesClient.currentServerResponseID()
        XCTAssertEqual(windowBefore, 0)
        XCTAssertNil(ridBefore)

        // Matching Final promotes and finalizes immediately!
        clock.advance(ms: 180.0)
        session.dispatchEventForTesting(.userTranscript("你好！", isFinal: true))

        let finalized = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return !session.isCommandRunnerActive
                && state.phase == .listening
                && state.floatingLabels.contains(where: { $0.text == "早完成回复" && !$0.isStreaming })
                && rid == "resp_spec_done_early"
        }
        XCTAssertTrue(finalized, "Already-completed speculative response must finalize immediately on matching Final")
        let windowAfter = await responsesClient.conversationSnapshot().items.count
        let syncedAfter = await responsesClient.currentSyncedItemCount()
        let reqCount = await recorder.requestCount()
        XCTAssertEqual(windowAfter, 2)
        XCTAssertEqual(syncedAfter, 2)
        XCTAssertEqual(reqCount, 1)
    }

    // MARK: - 2. Speculative MISS (Text Mismatch -> Cancel Stream, Zero Side Effects, Fallback Submit)

    @MainActor
    func testSpeculativeMissTextMismatchCancelsStreamLeavesConversationUntouchedAndExecutesFallback() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)

        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-miss-mismatch",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: request, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let pressedKeys = TTFT4LockedBox<[String]>([])
        let clickedCount = TTFT4LockedBox(0)
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.example.app", pid: 5001) },
            clickAction: { _, _, _, _ in clickedCount.value += 1 },
            pressKeysAction: { keyCombo, _ in
                pressedKeys.value.append(keyCombo)
                return true
            },
            postActionSleep: { _ in }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: env
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Establish Turn 1 so we verify lastServerResponseID & syncedItemCount stay intact on MISS!
        session.submitTextPrompt("第一轮")
        let t1Launched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(t1Launched)
        let rawT1Handle = await recorder.handle(at: 0)
        let t1Handle = try XCTUnwrap(rawT1Handle)
        await t1Handle.yieldSSE(sseCompletedPayload(responseID: "resp_base_1", deltas: ["ink text1 white 24 400,200:完成\n"]))
        await t1Handle.finish()
        let t1Done = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return !session.isCommandRunnerActive && rid == "resp_base_1"
        }
        XCTAssertTrue(t1Done)

        // Launch speculative on partial "打开日历" and buffer a destructive command inside the speculative stream.
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)

        let specLaunched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(specLaunched)
        let rawSpecHandle = await recorder.handle(at: 1)
        let specHandle = try XCTUnwrap(rawSpecHandle)
        await specHandle.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_bad\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"press cmd+q\\n\"}\n\n"
        )
        try? await Task.sleep(nanoseconds: 40_000_000)

        // Deliver mismatched Final "打开备忘录" -> MUST discard speculative stream and fall back to normal submitPrompt!
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true))

        // 1. Speculative HTTP stream MUST be cancelled (HTTP/2 RST_STREAM equivalent).
        let specCancelled = await specHandle.waitForTermination(timeoutSeconds: 2.0)
        XCTAssertTrue(specCancelled, "Mismatched speculative HTTP stream must be cancelled immediately")

        // 2. Fallback request #3 launches cleanly using the UNTOUCHED `resp_base_1` chain!
        let fallbackLaunched = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(fallbackLaunched)
        let rawFallbackHandle = await recorder.handle(at: 2)
        let fallbackHandle = try XCTUnwrap(rawFallbackHandle)
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(
            bodies[2]["previous_response_id"] as? String,
            "resp_base_1",
            "Discarded speculative request must leave lastServerResponseID & prompt cache chain 100% untouched"
        )
        let fallbackInput = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
        XCTAssertEqual(fallbackInput.count, 1, "Fallback turn must send only the single delta user turn")
        let fallbackInputText = (fallbackInput[0]["content"] as? [[String: Any]])?
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n") ?? ""
        XCTAssertTrue(fallbackInputText.contains("打开备忘录"))
        XCTAssertFalse(fallbackInputText.contains("打开日历"))

        // Complete fallback turn with a safe click + stop.
        await fallbackHandle.yieldSSE(sseCompletedPayload(
            responseID: "resp_fallback_2",
            deltas: ["click\nstop\n"]
        ))
        await fallbackHandle.finish()

        let fallbackCompleted = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return !session.isCommandRunnerActive
                && clickedCount.value == 1
                && rid == "resp_fallback_2"
        }
        XCTAssertTrue(fallbackCompleted)

        // ZERO commands from the discarded speculative response ever executed!
        XCTAssertTrue(pressedKeys.value.isEmpty, "Discarded speculative command `press cmd+q` must NEVER execute")

        // Telemetry records `hit: false, reason: "text_mismatch"`.
        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, false)
        XCTAssertEqual(outcome["reason"] as? String, "text_mismatch")
    }

    // MARK: - 3. Speculative MISS (Frontmost Switch, Display Switch, Interrupt, HTTP Failure)

    @MainActor
    func testSpeculativeMissOnFrontmostChangeDisplayChangeInterruptAndSpeculativeFailure() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let nextStatusCode = TTFT4LockedBox<Int>(200)
        let frontBox = TTFT4LockedBox(AppIdentity(name: "AppA", bundleID: "com.example.appa", pid: 1001))
        let displayBox = TTFT4LockedBox<CGDirectDisplayID>(401)
        let frame1 = try makeSolidFrame(displayID: 401)
        let clickedCount = TTFT4LockedBox(0)

        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-miss-invariants",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                let status = nextStatusCode.value
                nextStatusCode.value = 200
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: request, handle: handle)
                if status >= 400 {
                    await handle.yieldSSE("{\"error\":{\"message\":\"upstream failure\"}}")
                    await handle.finish()
                }
                return TerraHTTPStreamResponse(statusCode: status, chunks: stream)
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame1 },
                frontmostAppProvider: { frontBox.value },
                clickAction: { _, _, _, _ in clickedCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { displayBox.value }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Subcase A: Frontmost app PID changes before Final -> `"frontmost_changed"` + fallback runs!
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开菜单", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let launchedA = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(launchedA)
        let rawSpecA = await recorder.handle(at: 0)
        let specA = try XCTUnwrap(rawSpecA)
        await specA.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"spec_a\"}}\n\nevent: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\\n\"}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        frontBox.value = AppIdentity(name: "AppB", bundleID: "com.example.appb", pid: 2002)
        session.dispatchEventForTesting(.userTranscript("打开菜单", isFinal: true))
        let terminatedA = await specA.waitForTermination()
        XCTAssertTrue(terminatedA)
        let launchedFbA = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(launchedFbA)
        XCTAssertEqual(clickedCount.value, 0, "Discarded speculative click must not execute on app switch")
        let rawFallbackA = await recorder.handle(at: 1)
        let fallbackA = try XCTUnwrap(rawFallbackA)
        await fallbackA.yieldSSE(sseCompletedPayload(responseID: "resp_fb_a", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fallbackA.finish()
        let doneA = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneA)

        // Subcase B: Active display changes before Final -> `"display_changed"` + fallback runs!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("切屏操作", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let launchedB = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(launchedB)
        let rawSpecB = await recorder.handle(at: 2)
        let specB = try XCTUnwrap(rawSpecB)
        await specB.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"spec_b\"}}\n\nevent: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\\n\"}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        displayBox.value = 502
        session.dispatchEventForTesting(.userTranscript("切屏操作", isFinal: true))
        let terminatedB = await specB.waitForTermination()
        XCTAssertTrue(terminatedB)
        let launchedFbB = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(launchedFbB)
        XCTAssertEqual(clickedCount.value, 0)
        let rawFallbackB = await recorder.handle(at: 3)
        let fallbackB = try XCTUnwrap(rawFallbackB)
        await fallbackB.yieldSSE(sseCompletedPayload(responseID: "resp_fb_b", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fallbackB.finish()
        let doneB = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneB)

        // Subcase C: `interrupt()` fires before Final -> `"cancelled"`, zero actions, late Final dropped!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("帮我打开日历", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let launchedC = await waitUntil { await recorder.requestCount() == 5 }
        XCTAssertTrue(launchedC)
        let rawSpecC = await recorder.handle(at: 4)
        let specC = try XCTUnwrap(rawSpecC)
        await specC.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"spec_c\"}}\n\nevent: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\\n\"}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        session.interrupt()
        let terminatedC = await specC.waitForTermination()
        XCTAssertTrue(terminatedC)
        session.dispatchEventForTesting(.userTranscript("帮我打开日历", isFinal: true))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countAfterCancel = await recorder.requestCount()
        XCTAssertEqual(countAfterCancel, 5, "Interrupted utterance must neither promote nor trigger fallback")
        XCTAssertEqual(clickedCount.value, 0)

        // Subcase D: Speculative HTTP 500 failure -> silent while unpromoted, fallback on Final -> `"speculative_failed"`!
        nextStatusCode.value = 500
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("重试测试", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let launchedD = await waitUntil { await recorder.requestCount() == 6 }
        XCTAssertTrue(launchedD)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(state.lastError, "Unpromoted speculative HTTP 500 must NEVER surface an error to formal UI")

        session.dispatchEventForTesting(.userTranscript("重试测试", isFinal: true))
        let launchedFbD = await waitUntil { await recorder.requestCount() == 7 }
        XCTAssertTrue(launchedFbD)
        let rawFallbackD = await recorder.handle(at: 6)
        let fallbackD = try XCTUnwrap(rawFallbackD)
        await fallbackD.yieldSSE(sseCompletedPayload(responseID: "resp_fb_d", deltas: ["ink text1 white 24 400,200:恢复\n"]))
        await fallbackD.finish()
        let doneD = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneD)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let reasons = records
            .filter { ($0["name"] as? String) == "speculative.outcome" }
            .compactMap { $0["reason"] as? String }
        XCTAssertEqual(reasons, ["frontmost_changed", "display_changed", "cancelled", "speculative_failed"])
    }

    // MARK: - 4. Kill Switch & Trigger Safety Guards

    @MainActor
    func testSpeculativeKillSwitchAndSafeTriggerGuards() async throws {
        // EnvConfig parsing contract: default true, "0"/"false"/"off" disable cleanly.
        XCTAssertTrue(EnvConfig(values: [:]).speculativePartialASREnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"]).speculativePartialASREnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "true"]).speculativePartialASREnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"]).speculativePartialASREnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "false"]).speculativePartialASREnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "off"]).speculativePartialASREnabled)

        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()

        // 1) Kill switch (`SKYDIVE_SPECULATIVE_PARTIAL_ASR=0`): ZERO speculative requests on stablePartial/speechStopped.
        let disabledCfg = makeTestEnvConfig(speculativeFlag: "0")
        let disabledRecorder = TTFT4StreamRecorder()
        let disabledClient = TerraResponsesClient(
            config: disabledCfg,
            model: "gpt-6.1-terra",
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await disabledRecorder.record(request: req, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let disabledSession = DesktopSession(
            state: state,
            config: disabledCfg,
            realtime: disabledClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 100) }
            )
        )
        state.isVoiceActive = true
        state.phase = .listening
        disabledSession.dispatchEventForTesting(.speechStarted)
        disabledSession.dispatchEventForTesting(.stablePartialTranscript("打开日历", utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 400, frameCount: 20)))
        disabledSession.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false))
        disabledSession.dispatchEventForTesting(.speechStopped)
        try? await Task.sleep(nanoseconds: 60_000_000)
        let disabledCount = await disabledRecorder.requestCount()
        XCTAssertEqual(disabledCount, 0, "SKYDIVE_SPECULATIVE_PARTIAL_ASR=0 must completely disable speculation")
        XCTAssertFalse(disabledSession.hasPendingSpeculativeTurnForTesting)

        // 2) Enabled mode guards: cancel phrases ("停"/"算了"), far-field RMS (0.008 < 0.015), and active-turn barge-in never speculate.
        let enabledCfg = makeTestEnvConfig(speculativeFlag: "1")
        let guardRecorder = TTFT4StreamRecorder()
        let guardClient = TerraResponsesClient(
            config: enabledCfg,
            model: "gpt-6.1-terra",
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await guardRecorder.record(request: req, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let guardSession = DesktopSession(
            state: state,
            config: enabledCfg,
            realtime: guardClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 100) }
            )
        )
        state.isVoiceActive = true
        state.phase = .listening

        // Explicit cancel/stop phrases MUST NOT trigger speculation.
        for stopPhrase in ["停", "算了", "stop", "cancel", "   "] {
            guardSession.dispatchEventForTesting(.speechStarted)
            guardSession.dispatchEventForTesting(.userTranscript(stopPhrase, isFinal: false))
            guardSession.dispatchEventForTesting(.speechStopped)
        }
        // Far-field RMS (0.008 < 0.015) MUST NOT trigger speculation.
        let farField = SpeechUtteranceMetrics(peakRMS: 0.008, meanRMS: 0.004, speechDurationMs: 320, frameCount: 16)
        guardSession.dispatchEventForTesting(.speechStarted)
        guardSession.dispatchEventForTesting(.stablePartialTranscript("打开日历", utteranceMetrics: farField))
        try? await Task.sleep(nanoseconds: 60_000_000)
        let afterGuards = await guardRecorder.requestCount()
        XCTAssertEqual(afterGuards, 0, "Stop/cancel phrases, blank text, and far-field RMS must never trigger speculation")

        // Active turn (`hasActiveTurn == true`) MUST NOT trigger speculation on partials or speechStopped.
        guardSession.submitTextPrompt("正在执行任务")
        let activeTurnStarted = await waitUntil { await guardRecorder.requestCount() == 1 }
        XCTAssertTrue(activeTurnStarted)
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 360, frameCount: 18)
        guardSession.dispatchEventForTesting(.stablePartialTranscript("打开备忘录", utteranceMetrics: nearField))
        guardSession.dispatchEventForTesting(.speechStopped)
        try? await Task.sleep(nanoseconds: 60_000_000)
        let duringActiveTurn = await guardRecorder.requestCount()
        XCTAssertEqual(duringActiveTurn, 1, "Active turn must never launch speculative inference")
    }

    // MARK: - 5. End-to-End 160ms Stable Partial -> TerraVoiceDirectTransport -> Speculative HIT

    @MainActor
    func testEndToEndStablePartialAfter160msSilenceLaunchesSpeculationThroughTerraVoiceDirectTransport() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let vadClock = TTFT4FakeClock(start: 300.0)
        let sessionClock = TTFT4FakeClock(start: 300.0)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)

        // 8 speech frames (160ms) + 12 silence frames (240ms) -> hits >= 160ms stable partial BEFORE 600ms commit!
        let speechDetector = TTFT4StubSpeechDetector(
            probabilities: Array(repeating: 0.95, count: 8) + Array(repeating: 0.02, count: 20)
        )
        let vadConfig = HybridVoiceActivityDetector.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.02,
            speechStopThreshold: 0.01,
            silenceDurationMs: 600,
            minSpeechMs: 120,
            preRollChunks: 1,
            minOnsetFrames: 2,
            minUtterancePeakRMS: 0.015
        )
        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .maiTranscribe2Streaming,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadConfig,
                idleDormancySeconds: 0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            speechDetector: speechDetector,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { vadClock.now }
        )
        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-e2e-stable",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: req, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 888) },
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { sessionClock.now }
        await session.wireRealtimeEventsForTesting()
        try await transport.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_e2e"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_e2e","audio":{"input":{"transcription":{"model":"mai-transcribe-2-streaming"}}}}}"#)

        state.isVoiceActive = true
        state.phase = .listening

        // 1. Stream 160ms of near-field speech (`rms = 0.06`).
        let speechChunk = makeSinePCM16(durationMs: 20, targetRMS: 0.06)
        let floorChunk = makeSinePCM16(durationMs: 20, targetRMS: 0.002)
        for _ in 0..<8 {
            vadClock.advance(ms: 20)
            await sttClient.appendAudioPCM16(speechChunk)
        }

        // 2. Voice Live streams intermediate hypothesis while speaking.
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_e2e","intermediate":"打开计算器"}"#)

        // 3. Stream 180ms of trailing silence (9 x 20ms >= 160ms stability window, still < 600ms VAD silence commit!).
        for _ in 0..<9 {
            vadClock.advance(ms: 20)
            await sttClient.appendAudioPCM16(floorChunk)
        }

        // Speculative request MUST have launched ALREADY on `.stablePartial` BEFORE `speechStopped`!
        let specLaunchedEarly = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specLaunchedEarly, "160ms stable partial must trigger speculative inference before speechStopped")
        let rawSpecHandle = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpecHandle)
        await specHandle.yieldSSE(sseCompletedPayload(
            responseID: "resp_e2e_spec",
            deltas: ["ink text1 white 24 400,200:已打开\n"]
        ))
        await specHandle.finish()

        // 4. Commit and deliver matching Final transcript -> promotes cleanly!
        sessionClock.advance(ms: 260)
        try await sttClient.commitAudioBuffer()
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_e2e"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_e2e","transcript":"打开计算器。"}"#)

        let promoted = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return state.floatingLabels.contains(where: { $0.text == "已打开" && !$0.isStreaming })
                && rid == "resp_e2e_spec"
        }
        XCTAssertTrue(promoted)
        let totalReqs = await recorder.requestCount()
        XCTAssertEqual(totalReqs, 1)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, true)
    }

    // MARK: - 6. Hygiene Fix 1: Cross-Utterance Cancelled Final Counter (`A cancel -> B speechStarted -> late A final -> B executes`)

    @MainActor
    func testHygiene1CrossUtteranceCancelledFinalDropsLateAWhilePreservingAndExecutingB() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let transport = TTFT4SimpleMockTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        state.isVoiceActive = true
        state.phase = .listening

        // 1. Utterance A stops speaking -> awaiting ASR final.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("删掉全部文件", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        // 2. User cancels A BEFORE A's final arrives -> pendingCancelledFinalCount becomes 1.
        session.interrupt()
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 1)

        // 3. Utterance B starts speaking BEFORE late A final arrives -> counter MUST stay 1 (NOT wiped!).
        session.dispatchEventForTesting(.speechStarted)
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 1, ".speechStarted for B must NEVER wipe cancelled count for A")
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)
        XCTAssertEqual(state.transcriptFeedback.text, "打开日历")

        // 4. Late A final arrives while B is actively speaking -> MUST drop A, decrement to 0, and preserve B's HUD!
        session.dispatchEventForTesting(.userTranscript("删掉全部文件", isFinal: true))
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 0)
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial, "Dropping late A must NOT wipe active utterance B's HUD")
        XCTAssertEqual(state.transcriptFeedback.text, "打开日历")
        try? await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterLateA = await transport.sentTexts
        XCTAssertTrue(sentAfterLateA.isEmpty, "Late cancelled A final must NEVER trigger submitPrompt")

        // 5. Utterance B finishes and its final arrives -> B executes cleanly!
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true))
        let sentB = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sentB)
        let textsB = await transport.sentTexts
        XCTAssertTrue(textsB[0].contains("打开日历"))
        XCTAssertFalse(textsB[0].contains("删掉全部文件"))

        // 6. Multi-cancel verification: A cancelled, B cancelled, C starts -> late A and late B both dropped, C executes!
        session.interrupt()
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.interrupt() // count = 1
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.interrupt() // count = 2
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 2)

        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("late A", isFinal: true))
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 1)
        session.dispatchEventForTesting(.userTranscript("late B", isFinal: true))
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 0)
        session.dispatchEventForTesting(.userTranscript("执行 C", isFinal: true))

        let sentC = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(sentC)
        let allTexts = await transport.sentTexts
        XCTAssertTrue(allTexts[1].contains("执行 C"))
    }

    // MARK: - 7. Hygiene Fix 2: Empty ASR `.completed` Recovers `.transcribing` HUD Back to `.listening`

    @MainActor
    func testHygiene2EmptyASRCompletedClearsTranscribingHUDBackToListeningEndToEnd() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame()

        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .maiTranscribe2Streaming,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: req, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 999) }
            )
        )
        await session.wireRealtimeEventsForTesting()
        try await transport.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_empty"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_empty","audio":{"input":{"transcription":{"model":"mai-transcribe-2-streaming"}}}}}"#)

        state.isVoiceActive = true
        state.phase = .listening

        // 1. Speech starts, produces partial, stops -> HUD enters `.thinking` / "转写中…" / `.transcribing`.
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_blank","intermediate":"嗯"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)

        let enteredTranscribing = await waitUntil {
            state.phase == .thinking
                && state.statusText == "转写中…"
                && state.transcriptFeedback.phase == .transcribing
        }
        XCTAssertTrue(enteredTranscribing)
        let launchedBlankSpec = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(launchedBlankSpec)
        let rawSpecHandle = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpecHandle)

        // 2. Voice Live returns whitespace-only `.completed` -> MUST recover HUD back to `.listening`,
        // discard pending speculation with `"empty_final"`, and NEVER call submitPrompt!
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_blank"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_blank","transcript":"   \n  "}"#)

        let recovered = await waitUntil {
            state.phase == .listening
                && state.statusText == "正在聆听…"
                && state.transcriptFeedback.phase == .hidden
        }
        XCTAssertTrue(recovered, "Empty/whitespace .completed must recover HUD cleanly back to .listening")
        let specTerminated = await specHandle.waitForTermination()
        XCTAssertTrue(specTerminated, "Empty final must cancel pending speculative stream")
        let reqCount = await recorder.requestCount()
        XCTAssertEqual(reqCount, 1, "Empty .completed must NEVER invoke submitPrompt()")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, false)
        XCTAssertEqual(outcome["reason"] as? String, "empty_final")
    }

    // MARK: - 8. Hygiene Fix 3: `response.incomplete` Discards Truncated Half-Line Command

    @MainActor
    func testHygiene3ResponseIncompleteDiscardsTruncatedHalfLineCommandWithoutExecuting() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame()

        let responsesClient = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "ttft4-incomplete",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    capturedContinuation = cont
                }
                capturedContinuation.onTermination = { _ in
                    Task { await handle.markTerminated() }
                }
                await handle.attach(capturedContinuation)
                await recorder.record(request: req, handle: handle)
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let movedCount = TTFT4LockedBox(0)
        let clickedCount = TTFT4LockedBox(0)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 777) },
                clickAction: { _, _, _, _ in clickedCount.value += 1 },
                moveAction: { _ in movedCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Verify TerraSSEParser emits `.responseIncomplete` (distinct from `.responseCompleted`).
        var parser = TerraSSEParser()
        let parsed = parser.feed(Data(sseCompletedPayload(
            responseID: "resp_parse_inc",
            deltas: ["click"],
            incomplete: true
        ).utf8))
        XCTAssertTrue(parsed.contains(where: {
            if case .responseIncomplete = $0 { return true }
            return false
        }), "TerraSSEParser must emit .responseIncomplete for response.incomplete SSE frames")
        XCTAssertFalse(parsed.contains(where: {
            if case .responseCompleted = $0 { return true }
            return false
        }))

        // Case A: Standalone truncated `"click"` (cut off from `"click right\n"`) with `response.incomplete` -> ZERO clicks!
        session.submitTextPrompt("右键点击")
        let launchedIncA = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(launchedIncA)
        let rawHandleA = await recorder.handle(at: 0)
        let handleA = try XCTUnwrap(rawHandleA)
        await handleA.yieldSSE(sseCompletedPayload(
            responseID: "resp_inc_a",
            deltas: ["click"], // NO trailing newline — truncated half-line!
            incomplete: true
        ))
        await handleA.finish()

        let finishedA = await waitUntil {
            !session.isCommandRunnerActive && state.phase == .idle
        }
        XCTAssertTrue(finishedA, "Truncated response.incomplete must complete turn cleanly without hanging")
        XCTAssertEqual(clickedCount.value, 0, "Truncated `click` from `response.incomplete` must NEVER execute")
        let ridAfterInc = await responsesClient.currentServerResponseID()
        XCTAssertNil(ridAfterInc, "response.incomplete must invalidate previous_response_id chain")

        // Case B: Complete `"move 300,200\n"` followed by truncated `"click"` -> executes ONLY `move`, discards `"click"`!
        session.submitTextPrompt("移动并右键")
        let launchedIncB = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(launchedIncB)
        let rawHandleB = await recorder.handle(at: 1)
        let handleB = try XCTUnwrap(rawHandleB)
        await handleB.yieldSSE(sseCompletedPayload(
            responseID: "resp_inc_b",
            deltas: ["move 300,200\n", "click"],
            incomplete: true
        ))
        await handleB.finish()

        let movedB = await waitUntil {
            movedCount.value == 1 && !session.isCommandRunnerActive
        }
        XCTAssertTrue(movedB)
        XCTAssertEqual(clickedCount.value, 0, "Trailing truncated `click` after complete `move` must NEVER execute")

        // Complete continuation turn cleanly if triggered by `move`.
        if await waitUntil(timeoutSeconds: 0.5, condition: { await recorder.requestCount() == 3 }) {
            if let contHandle = await recorder.handle(at: 2) {
                await contHandle.yieldSSE(sseCompletedPayload(responseID: "resp_inc_b_cont", deltas: ["stop\n"]))
                await contHandle.finish()
                _ = await waitUntil { state.phase == .idle }
            }
        }

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let discardedEvents = records.filter { ($0["name"] as? String) == "response.incomplete_trailing_discarded" }
        XCTAssertGreaterThanOrEqual(discardedEvents.count, 2)
        let firstDiscarded = try XCTUnwrap(discardedEvents.first)
        XCTAssertEqual(firstDiscarded["discarded_preview"] as? String, "click")
    }
}
