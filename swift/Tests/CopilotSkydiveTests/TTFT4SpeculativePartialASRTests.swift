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

private actor TTFT4SuspendedPromoteMockTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var startedSpeculativeIDs: [UUID] = []
    private(set) var discardedSpeculativeIDs: [UUID] = []
    private(set) var cancelledPromotedIDs: [UUID] = []
    private(set) var cancelResponseCallCount: Int = 0
    private(set) var formalSentTexts: [String] = []
    private var promoteEnteredWaiter: CheckedContinuation<Void, Never>?
    private var promoteReleaseWaiter: CheckedContinuation<Void, Never>?
    private var promoteEntered = false

    nonisolated var supportsSpeculativeResponses: Bool { true }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        formalSentTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}

    func cancelResponse() async {
        cancelResponseCallCount += 1
    }

    func resetConversation(rotateCacheKey: Bool) async {}

    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment]) async -> UUID? {
        let id = UUID()
        startedSpeculativeIDs.append(id)
        return id
    }

    private var nextPromoteFailureReason: String?

    func setNextPromoteFailureReason(_ reason: String?) {
        nextPromoteFailureReason = reason
    }

    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        promoteEntered = true
        if let waiter = promoteEnteredWaiter {
            promoteEnteredWaiter = nil
            waiter.resume()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            promoteReleaseWaiter = cont
        }
        if let failReason = nextPromoteFailureReason {
            nextPromoteFailureReason = nil
            return .failed(reason: failReason)
        }
        return .promoted(SpeculativePromotionSnapshot(
            id: id,
            receivedResponseCreated: true,
            bufferedDeltas: ["click\n"],
            isCompleted: false
        ))
    }

    func waitUntilPromoteEntered() async {
        if promoteEntered { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            promoteEnteredWaiter = cont
        }
    }

    func releasePromote() {
        promoteEntered = false
        if let waiter = promoteReleaseWaiter {
            promoteReleaseWaiter = nil
            waiter.resume()
        }
    }

    func discardSpeculativeResponse(id: UUID) async {
        discardedSpeculativeIDs.append(id)
    }

    func cancelPromotedSpeculativeResponse(id: UUID) async {
        cancelledPromotedIDs.append(id)
    }
}

private actor TTFT4MetricsProxyTransport: RealtimeTransport {
    let inner: ResponsesClient
    let metricsBox = TTFT4LockedBox<SpeechUtteranceMetrics?>(nil)

    init(inner: ResponsesClient) {
        self.inner = inner
    }

    nonisolated var supportsSpeculativeResponses: Bool { inner.supportsSpeculativeResponses }
    nonisolated var speculativeSkipReason: String? { inner.speculativeSkipReason }
    nonisolated func lastSpeechStoppedUtteranceMetrics() -> SpeechUtteranceMetrics? { metricsBox.value }
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async { await inner.setEventHandler(handler) }
    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func connected() async -> Bool { await inner.connected() }
    func appendAudioPCM16(_ pcmData: Data) async { await inner.appendAudioPCM16(pcmData) }
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        try await inner.sendUserText(text, attachedJPEG: attachedJPEG, triggerResponse: triggerResponse)
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        try await inner.sendScreenAttachment(jpeg, caption: caption)
    }
    func createResponse() async throws { try await inner.createResponse() }
    func cancelResponse() async { await inner.cancelResponse() }
    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        await inner.startSpeculativeResponse(text, attachedImages: attachedImages, utteranceID: utteranceID, attempt: attempt)
    }
    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        await inner.promoteSpeculativeResponse(id: id)
    }
    func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async {
        await inner.abortSpeculativePromotion(id: id, responseGeneration: responseGeneration)
    }
    func discardSpeculativeResponse(id: UUID) async { await inner.discardSpeculativeResponse(id: id) }
    func cancelPromotedSpeculativeResponse(id: UUID) async { await inner.cancelPromotedSpeculativeResponse(id: id) }
}

private actor TTFT4SuspendedStartMockTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var discardedSpeculativeIDs: [UUID] = []
    private(set) var formalSentTexts: [String] = []
    private var startDispatched = false
    private var dispatchedWaiter: CheckedContinuation<Void, Never>?
    private var releaseStartWaiter: CheckedContinuation<Void, Never>?
    private(set) var returnedID: UUID?

    nonisolated var supportsSpeculativeResponses: Bool { true }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async { self.handler = handler }
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        formalSentTexts.append(text)
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}

    func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        guard attempt?.tryMarkDispatched() ?? true else { return nil }
        startDispatched = true
        if let waiter = dispatchedWaiter {
            dispatchedWaiter = nil
            waiter.resume()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            releaseStartWaiter = cont
        }
        let id = UUID()
        returnedID = id
        return id
    }

    func waitUntilDispatched() async {
        if startDispatched { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            dispatchedWaiter = cont
        }
    }

    func releaseStart() {
        if let waiter = releaseStartWaiter {
            releaseStartWaiter = nil
            waiter.resume()
        }
    }

    func discardSpeculativeResponse(id: UUID) async {
        discardedSpeculativeIDs.append(id)
    }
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

    @MainActor
    func testVisualHandoffSurvivesTwoRealResponseRollbacks() async throws {
        try await checkVisualHandoffRollback(promoteMiddleRequest: false)
    }

    @MainActor
    func testVisualHandoffSurvivesRollbackAfterLiveSpeculativePromotion() async throws {
        try await checkVisualHandoffRollback(promoteMiddleRequest: true)
    }

    @MainActor
    private func checkVisualHandoffRollback(promoteMiddleRequest: Bool) async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let cfg = makeTestEnvConfig()
        let recorder = TTFT4StreamRecorder()
        let telemetry = TelemetryLogger(enabledOverride: false)
        let client = ResponsesClient(
            config: cfg, model: "test", telemetry: telemetry,
            headersProviderOverride: { [:] },
            streamExecutorOverride: { request in
                let handle = TTFT4ControlledStreamHandle()
                let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
                await handle.attach(continuation)
                await recorder.record(request: request, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state, config: cfg, realtime: client, telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Test", bundleID: "com.example.test", pid: 401) }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        session.dispatchEventForTesting(.userTranscript("Draw a flower", isFinal: true))
        guard await waitUntil(condition: { await recorder.requestCount() == 1 }),
              let a = await recorder.handle(at: 0) else { return XCTFail("Missing first request") }
        await a.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_a\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"circle 120,150,20 red id bloom\\n\"}\n\n"
        )
        guard await waitUntil(condition: { !session.drawingOverlay.allDrawings().isEmpty }) else {
            return XCTFail("Expected a visible edit before interrupting the stream")
        }

        if promoteMiddleRequest {
            session.interrupt(playCue: false)
            guard await waitUntil(condition: { await client.conversationSnapshot().items.isEmpty }) else {
                return XCTFail("Expected the first input to roll back before speculation")
            }
            session.dispatchEventForTesting(.speechStarted)
            session.dispatchEventForTesting(.userTranscript("Make it blue", isFinal: false))
            session.dispatchEventForTesting(.speechStopped)
        } else {
            session.dispatchEventForTesting(.userTranscript("Make it blue", isFinal: true))
        }
        guard await waitUntil(condition: { await recorder.requestCount() == 2 }),
              let b = await recorder.handle(at: 1) else { return XCTFail("Missing second request") }
        await b.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_b\"}}\n\n")
        if promoteMiddleRequest {
            session.dispatchEventForTesting(.userTranscript("Make it blue", isFinal: true))
        }
        guard await waitUntil(condition: { state.phase == .responding }) else {
            return XCTFail("Expected a live, uncommitted response")
        }
        session.dispatchEventForTesting(.userTranscript("Use a wider outline", isFinal: true))
        guard await waitUntil(condition: { await recorder.requestCount() == 3 }) else {
            return XCTFail("Missing third request")
        }
        let bodies = try await recorder.decodedBodies()
        for body in bodies.suffix(2) {
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            XCTAssertEqual(input.count, 1, "The prior uncommitted input must not survive in history")
            let content = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
            let text = content.compactMap { $0["text"] as? String }.joined()
            XCTAssertTrue(text.contains("Draw a flower"))
            XCTAssertTrue(text.contains("circle id bloom"))
            XCTAssertEqual(text.components(separatedBy: "Interrupted drawing:").count, 2)
            XCTAssertFalse(text.contains("[Earlier unexecuted voice]: Draw a flower"))
        }
        let committed = await client.currentCommittedItemCount()
        XCTAssertEqual(committed, 0)
        await client.cancelResponse()
        session.interrupt(playCue: false)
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

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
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

        // Verify telemetry `"speculative.outcome"` recorded hit: true, trigger_source, request_dispatched, utterance_id, head_start_ms >= 200, buffered_chars > 0.
        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, true)
        XCTAssertEqual(outcome["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcome["request_dispatched"] as? Bool, true)
        XCTAssertFalse(((outcome["utterance_id"] as? String) ?? "").isEmpty)
        XCTAssertGreaterThanOrEqual((outcome["head_start_ms"] as? NSNumber)?.doubleValue ?? 0.0, 200.0)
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

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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

    @MainActor
    func testAdditivePromotionStreamsOrStopsBeforeFinalAndKeepsCommittedChainOnInterrupt() async throws {
        try await checkAdditiveHandoff(precompleted: false, maxTurns: 0)
        try await checkAdditiveHandoff(precompleted: true, maxTurns: 2)
    }

    @MainActor
    func testPrecompletedAdditiveStopRespectsContinuationLimit() async throws {
        try await checkAdditiveHandoff(precompleted: true, maxTurns: 1)
    }

    @MainActor
    private func checkAdditiveHandoff(precompleted: Bool, maxTurns: Int) async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let cfg = makeTestEnvConfig()
        let log = TelemetryLogger(enabledOverride: false)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let clicks = TTFT4LockedBox(0)
        let prefixRead = TTFT4LockedBox(false)
        let prefixData = Data(sseCompletedPayload(responseID: "resp_prefix", deltas: ["click\nstop\n"]).utf8)
        let client = ResponsesClient(
            config: cfg, model: "gpt-4.1", sessionID: "additive-handoff", telemetry: log,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                let handle = TTFT4ControlledStreamHandle()
                if precompleted, await recorder.requestCount() == 0 {
                    // The parser requests EOF only after processing the prior chunk, including
                    // response.completed. Signalling here proves pre-completion without a sleep.
                    let sent = TTFT4LockedBox(false)
                    let stream = AsyncThrowingStream<Data, Error>(unfolding: {
                        if sent.value {
                            prefixRead.value = true
                            return nil
                        }
                        sent.value = true
                        return prefixData
                    })
                    await recorder.record(request: request, handle: handle)
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                }
                let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
                continuation.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(continuation)
                await recorder.record(request: request, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let session = DesktopSession(
            state: state, config: cfg, realtime: client, telemetry: log,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                clickAction: { _, _, _, _ in clicks.value += 1 }, postActionSleep: { _ in }
            ), maxContinuationTurns: maxTurns
        )
        defer { session.interrupt(playCue: false) }
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening
        let uid = "prefix"
        let partial = "打开日历"
        let final = "打开日历，然后查看明天的会议"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
        session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: uid)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
        let started = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(started)
        let first = await recorder.handle(at: 0)
        let prefix = try XCTUnwrap(first)
        if precompleted {
            let consumed = await waitUntil { prefixRead.value }
            XCTAssertTrue(consumed)
        } else {
            await prefix.yieldSSE(
                "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_prefix\"}}\n\n" +
                "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\\n\"}\n\n"
            )
        }
        XCTAssertEqual(clicks.value, 0)
        session.dispatchEventForTesting(.userTranscript(final, isFinal: true), telemetryUtteranceID: uid)
        let replayed = await waitUntil { clicks.value == 1 }
        XCTAssertTrue(replayed)
        if !precompleted {
            let count = await recorder.requestCount()
            XCTAssertEqual(count, 1, "Do not start a continuation until the streaming prefix settles")
            await prefix.yieldSSE("event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_prefix\",\"status\":\"completed\"}}\n\n")
            await prefix.finish()
        }
        if maxTurns == 1 {
            let stopped = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(stopped)
            XCTAssertTrue(state.statusText.contains("已连续执行 1 轮"))
        } else {
            let continued = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(continued)
            let bodies = try await recorder.decodedBodies()
            let body = try XCTUnwrap(bodies.last)
            XCTAssertEqual(body["previous_response_id"] as? String, "resp_prefix")
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            let text = input.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            XCTAssertEqual(text.components(separatedBy: final).count, 2)
            XCTAssertFalse(text.contains("stop: Stopped."))
            let second = await recorder.handle(at: 1)
            let tail = try XCTUnwrap(second)
            await tail.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_uncommitted\"}}\n\n")
            session.interrupt(playCue: false)
            let cancelled = await tail.waitForTermination()
            XCTAssertTrue(cancelled)
        }
        let committed = await client.currentServerResponseID()
        let requests = await recorder.requestCount()
        XCTAssertEqual(committed, "resp_prefix")
        XCTAssertEqual(requests, maxTurns == 1 ? 1 : 2)
        XCTAssertEqual(clicks.value, 1, "Do not replay the prefix action after cancellation")
    }

    @MainActor
    func testSpeculativeAppendRequiresLiteralBoundaryAndNoCorrection() {
        for (partial, final) in [
            ("打开 Teams", "打开 Teams 然后给 Yulin 发消息"), ("Open Teams", "Open Teams and message Yulin"),
            ("打开日历", "打开日历，再切到明天"), ("Type 1", "Type 1 and press Tab"),
            ("打开微信找", "打开微信找别人聊聊"), ("看看", "看看别的选项"),
            ("Type -", "Type - then press Tab")
        ] {
            XCTAssertTrue(DesktopSession.isSafeSpeculativeAppend(partial: partial, final: final), final)
        }
        for (partial, final) in [
            ("Search Ann", "Search Anna"), ("Type 1", "Type 10"), ("1.5", "1/5"), ("ABC", "abc"),
            ("Type 1", "Type 1.5"), ("Type 1", "Type 1,000"), ("Type 1", "Type 1%"),
            ("Type -", "Type -5"), ("open /tmp/", "open /tmp/a"), ("Type .", "Type .5"),
            ("cost $", "cost $10"), ("find #", "find #42"), ("mention @", "mention @张三"),
            ("open ~", "open ~/Notes"), ("Type +", "Type +7"), ("打开 Safari", "打开 Safari，先别操作"),
            ("Open a", "Open a.com"), ("Open A", "open A then B"), ("打开 日历", "打开日历再搜索"),
            ("打开 Safari", "打开 Safari 算了"), ("打开 Safari", "打开 Safari，别发"),
            ("打开 Safari", "打开 Safari，改成 Chrome"), ("Open Teams", "Open Teams, no, open Mail"),
            ("Type 1.5", "Type 1,5 then stop"), ("Search Anna", "Search Ann")
        ] {
            XCTAssertFalse(DesktopSession.isSafeSpeculativeAppend(partial: partial, final: final), final)
        }
    }

    @MainActor
    func testUnsafeAppendsDiscardBeforePromotionAndSubmitOnlyTheFinal() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let frame = try makeSolidFrame(displayID: 401)
        let transport = TTFT4SuspendedPromoteMockTransport()
        let session = DesktopSession(
            state: state, config: makeTestEnvConfig(), realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        defer { session.interrupt(playCue: false) }
        state.isVoiceActive = true
        for (index, pair) in [("Type 1", "Type 10"), ("打开 Safari", "打开 Safari 算了")].enumerated() {
            let uid = "unsafe_\(index)"
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.userTranscript(pair.0, isFinal: false), telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
            let started = await waitUntil { await transport.startedSpeculativeIDs.count == index + 1 }
            XCTAssertTrue(started)
            session.dispatchEventForTesting(.userTranscript(pair.1, isFinal: true), telemetryUtteranceID: uid)
            let discarded = await waitUntil {
                let requests = await transport.formalSentTexts
                let discardedIDs = await transport.discardedSpeculativeIDs
                return requests.count == index + 1 && requests.last?.contains(pair.1) == true && discardedIDs.count == index + 1
            }
            XCTAssertTrue(discarded, pair.1)
            session.interrupt(playCue: false)
        }
    }

    @MainActor
    func testDeferredSpeculationExpiresBeforeFinalOrDuringPromotionWithoutReplay() async throws {
        for expireDuringPromotion in [false, true] {
            let (state, cleanup) = try makeIsolatedState()
            defer { cleanup() }
            let url = makeTelemetryFile()
            defer { try? FileManager.default.removeItem(at: url) }
            let clock = TTFT4FakeClock(start: 100)
            let transport = TTFT4SuspendedPromoteMockTransport()
            let cfg = makeTestEnvConfig()
            let log = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: url)
            let clicks = TTFT4LockedBox(0)
            let frame = try makeSolidFrame(displayID: 401)
            let session = DesktopSession(
                state: state, config: cfg, realtime: transport, telemetry: log,
                environment: DesktopEnvironment(
                    captureFrame: { _ in frame },
                    frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                    clickAction: { _, _, _, _ in clicks.value += 1 }, postActionSleep: { _ in }
                )
            )
            defer { session.interrupt(playCue: false) }
            session.monotonicNowProvider = { clock.now }
            session.frontmostWindowIDProviderForTesting = { _ in 1 }
            session.activeDisplayIDProviderForTesting = { 401 }
            state.isVoiceActive = true
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "a")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "a")
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "b")
            session.dispatchEventForTesting(.userTranscript("older fragment", isFinal: true), telemetryUtteranceID: "a")
            session.dispatchEventForTesting(.userTranscript("current action", isFinal: false), telemetryUtteranceID: "b")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "b")
            let started = await waitUntil { await transport.startedSpeculativeIDs.count == 1 }
            XCTAssertTrue(started)
            XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["a"])
            if !expireDuringPromotion { clock.advance(ms: 16_000) }
            session.dispatchEventForTesting(.userTranscript("current action", isFinal: true), telemetryUtteranceID: "b")
            if expireDuringPromotion {
                await transport.waitUntilPromoteEntered()
                clock.advance(ms: 16_000)
                await transport.releasePromote()
            }
            let retried = await waitUntil { await transport.formalSentTexts.count == 1 }
            XCTAssertTrue(retried)
            let texts = await transport.formalSentTexts
            XCTAssertTrue(texts.first?.contains("current action") == true)
            XCTAssertFalse(texts.first?.contains("older fragment") == true)
            XCTAssertEqual(clicks.value, 0)
            let rolledBack = await transport.cancelledPromotedIDs.count
            XCTAssertEqual(rolledBack, expireDuringPromotion ? 1 : 0)
            log.flush()
            let outcomes = try readTelemetryRecords(at: url).filter { $0["name"] as? String == "speculative.outcome" }
            XCTAssertEqual(outcomes.count, 1)
            XCTAssertEqual(outcomes.first?["reason"] as? String, "deferred_fragments_changed")
        }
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

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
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

        // Telemetry records `hit: false, reason: "text_mismatch", trigger_source: "speech_stopped", request_dispatched: true`.
        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(outcome["hit"] as? Bool, false)
        XCTAssertEqual(outcome["reason"] as? String, "text_mismatch")
        XCTAssertEqual(outcome["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcome["request_dispatched"] as? Bool, true)
        XCTAssertFalse(((outcome["utterance_id"] as? String) ?? "").isEmpty)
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

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: status, chunks: stream)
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
        let disabledClient = ResponsesClient(
            config: disabledCfg,
            model: "gpt-4.1",
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await disabledRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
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
        let guardClient = ResponsesClient(
            config: enabledCfg,
            model: "gpt-4.1",
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await guardRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let guardTransport = TTFT4MetricsProxyTransport(inner: guardClient)
        let guardSession = DesktopSession(
            state: state,
            config: enabledCfg,
            realtime: guardTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 100) }
            )
        )
        state.isVoiceActive = true
        state.phase = .listening

        // Explicit cancel/stop phrases MUST NOT trigger speculation.
        let nearFieldMetrics = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 360, frameCount: 18)
        guardTransport.metricsBox.value = nearFieldMetrics
        for stopPhrase in ["停", "算了", "stop", "cancel", "   "] {
            guardSession.dispatchEventForTesting(.speechStarted)
            guardSession.dispatchEventForTesting(.userTranscript(stopPhrase, isFinal: false))
            guardSession.dispatchEventForTesting(.speechStopped)
        }
        // Real `.speechStopped` far-field RMS negative control (`peakRMS = 0.008 < 0.015`) MUST block speculation!
        // Yield & assert BEFORE starting the next utterance so a new `.speechStarted` can never mask a bogus launch.
        let farField = SpeechUtteranceMetrics(peakRMS: 0.008, meanRMS: 0.004, speechDurationMs: 320, frameCount: 16)
        guardTransport.metricsBox.value = farField
        guardSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_far_rms")
        guardSession.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false), telemetryUtteranceID: "u_far_rms")
        guardSession.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_far_rms")
        try? await Task.sleep(nanoseconds: 60_000_000)
        let afterFarField = await guardRecorder.requestCount()
        XCTAssertEqual(afterFarField, 0, "Far-field RMS (0.008) on speechStopped must never dispatch a speculative request")
        XCTAssertFalse(guardSession.hasPendingSpeculativeTurnForTesting, "Far-field RMS on speechStopped must never arm pending speculation")

        // Pre-stop `.stablePartialTranscript` (even with near-field RMS) MUST NOT trigger speculation!
        guardTransport.metricsBox.value = nearFieldMetrics
        guardSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_near_rms")
        guardSession.dispatchEventForTesting(.stablePartialTranscript("打开日历", utteranceMetrics: nearFieldMetrics), telemetryUtteranceID: "u_near_rms")
        try? await Task.sleep(nanoseconds: 60_000_000)
        let afterGuards = await guardRecorder.requestCount()
        XCTAssertEqual(afterGuards, 0, "Stop/cancel phrases, blank text, far-field RMS on speechStopped, and pre-stop stablePartial must never trigger speculation")
        XCTAssertFalse(guardSession.hasPendingSpeculativeTurnForTesting)

        // Positive control: same utterance with near-field RMS (`0.06 >= 0.015`) on `.speechStopped` DOES launch speculation!
        guardSession.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false), telemetryUtteranceID: "u_near_rms")
        guardSession.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_near_rms")
        let nearFieldLaunched = await waitUntil { await guardRecorder.requestCount() == 1 }
        XCTAssertTrue(nearFieldLaunched, "Near-field RMS (0.06) on speechStopped must launch speculation as positive control")
        guardSession.interrupt(playCue: false)

        // Active turn (`hasActiveTurn == true`) MUST NOT trigger speculation on partials or speechStopped.
        guardSession.submitTextPrompt("正在执行任务")
        let activeTurnStarted = await waitUntil { await guardRecorder.requestCount() == 2 }
        XCTAssertTrue(activeTurnStarted)
        guardSession.dispatchEventForTesting(.stablePartialTranscript("打开备忘录", utteranceMetrics: nearFieldMetrics))
        guardSession.dispatchEventForTesting(.speechStopped)
        try? await Task.sleep(nanoseconds: 60_000_000)
        let duringActiveTurn = await guardRecorder.requestCount()
        XCTAssertEqual(duringActiveTurn, 2, "Active turn must never launch speculative inference")
    }

    // MARK: - 5. End-to-End 160ms Stable Partial -> ResponsesVoiceDirectTransport -> Speculative HIT

    @MainActor
    func testEndToEndStablePartialAfter160msSilenceLaunchesSpeculationThroughResponsesVoiceDirectTransport() async throws {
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
                model: .streamingASR,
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
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let transport = ResponsesVoiceDirectTransport(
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
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_e2e","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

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
        try? await Task.sleep(nanoseconds: 60_000_000)

        // TTFT-4.1 (One Commit, One Bet): `.stablePartial` ONLY records Shadow & HUD state — ZERO LLM requests before `.speechStopped`!
        let reqCountBeforeStop = await recorder.requestCount()
        XCTAssertEqual(reqCountBeforeStop, 0, "160ms stable partial must NOT launch LLM speculation before speechStopped")
        XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting)
        XCTAssertEqual(state.liveTranscript, "打开计算器")

        // 4. Smart-Turn / audio commit triggers `.speechStopped` -> launches the SOLE speculative LLM request!
        try await sttClient.commitAudioBuffer()
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_e2e"}"#)

        let specLaunchedOnStop = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specLaunchedOnStop, "speechStopped must launch the sole speculative inference request")
        let rawSpecHandle = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpecHandle)
        await specHandle.yieldSSE(sseCompletedPayload(
            responseID: "resp_e2e_spec",
            deltas: ["ink text1 white 24 400,200:已打开\n"]
        ))
        await specHandle.finish()

        // 5. Deliver matching Final transcript -> promotes cleanly!
        sessionClock.advance(ms: 260)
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
        XCTAssertEqual(outcome["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcome["request_dispatched"] as? Bool, true)
        XCTAssertFalse(((outcome["utterance_id"] as? String) ?? "").isEmpty)

        let shadow = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.partial_shadow_eval" })
        XCTAssertEqual(shadow["had_stable_partial"] as? Bool, true)
        XCTAssertEqual(shadow["had_stopped_partial"] as? Bool, true)
        XCTAssertEqual(shadow["stable_strict_match"] as? Bool, true)
        XCTAssertEqual(shadow["stopped_strict_match"] as? Bool, true)
        XCTAssertEqual(shadow["strict_diff_kind"] as? String, "trailing_punctuation")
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
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let transport = ResponsesVoiceDirectTransport(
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
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_empty","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        state.isVoiceActive = true
        state.phase = .listening

        // 1. Speech starts, produces partial, stops -> HUD stays visually in `.listening` (zero cyan->purple flicker)
        //    while internal status enters "转写中…" / `.transcribing`.
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_blank","intermediate":"嗯"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)

        let enteredTranscribing = await waitUntil {
            state.phase == .listening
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

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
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
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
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

        // Verify ResponsesSSEParser emits `.responseIncomplete` (distinct from `.responseCompleted`).
        var parser = ResponsesSSEParser()
        let parsed = parser.feed(Data(sseCompletedPayload(
            responseID: "resp_parse_inc",
            deltas: ["click"],
            incomplete: true
        ).utf8))
        XCTAssertTrue(parsed.contains(where: {
            if case .responseIncomplete = $0 { return true }
            return false
        }), "ResponsesSSEParser must emit .responseIncomplete for response.incomplete SSE frames")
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

    // MARK: - 9. Round-1 Review Regressions (P0 + P1 + P2)

    @MainActor
    func testStrictPromotionMatcherRejectsInternalPunctuationAndCaseDifferencesWhileAcceptingTrailingPunctuation() async throws {
        // Pure unit contract for strictPromotionKey / matchesForSpeculativePromotion.
        XCTAssertFalse(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "输入 A/B", final: "输入 A.B"))
        XCTAssertFalse(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "输入 1.5", final: "输入 1/5"))
        XCTAssertFalse(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "type Hello", final: "type HELLO!"))
        XCTAssertFalse(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "   。", final: "."))
        XCTAssertTrue(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "帮我点一下中间", final: "帮我点一下中间。"))
        XCTAssertTrue(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "  Open Safari  ", final: "Open Safari."))
        XCTAssertTrue(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "打开计算器", final: "打开计算器？！"))
        XCTAssertTrue(PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: "输入 1.5", final: "输入 1.5."))

        // End-to-end gate check: `"输入 A/B"` partial vs `"输入 A.B"` final MUST reject speculation!
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("输入 A/B", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specStarted)
        let rawSpec = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpec)

        session.dispatchEventForTesting(.userTranscript("输入 A.B", isFinal: true))
        let cancelled = await specHandle.waitForTermination()
        XCTAssertTrue(cancelled, "Internal punctuation mismatch `A/B` vs `A.B` must cancel speculative stream")
        let fallbackStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(fallbackStarted)
        let rawFallback = await recorder.handle(at: 1)
        let fallbackHandle = try XCTUnwrap(rawFallback)
        await fallbackHandle.yieldSSE(sseCompletedPayload(responseID: "resp_ab_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fallbackHandle.finish()
        let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(done)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0]["hit"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["reason"] as? String, "text_mismatch")
    }

    @MainActor
    func testCancelledPromotionDoesNotCancelTurnBAndStalePromotedEventsNeverLeakIntoTurnB() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let cfg = makeTestEnvConfig()
        let frame = try makeSolidFrame(displayID: 401)
        let clickedCount = TTFT4LockedBox(0)

        // Part A: Cancelled promotion resuming after Turn B starts must use ID-scoped cancel (NEVER cancelResponse on Turn B!).
        let mockTransport = TTFT4SuspendedPromoteMockTransport()
        let sessionA = DesktopSession(
            state: state,
            config: cfg,
            realtime: mockTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                clickAction: { _, _, _, _ in clickedCount.value += 1 }
            )
        )
        sessionA.activeDisplayIDProviderForTesting = { 401 }
        sessionA.frontmostWindowIDProviderForTesting = { _ in 101 }
        state.isVoiceActive = true
        state.phase = .listening

        sessionA.dispatchEventForTesting(.speechStarted)
        sessionA.dispatchEventForTesting(.userTranscript("任务A", isFinal: false))
        sessionA.dispatchEventForTesting(.speechStopped)
        let launchedA = await waitUntil { await mockTransport.startedSpeculativeIDs.count == 1 }
        XCTAssertTrue(launchedA)
        let firstSpecID = await mockTransport.startedSpeculativeIDs.first
        let specID = try XCTUnwrap(firstSpecID)

        // Trigger Final A -> enters promoteSpeculativeResponse(id:) and suspends.
        sessionA.dispatchEventForTesting(.userTranscript("任务A", isFinal: true))
        await mockTransport.waitUntilPromoteEntered()

        // Turn B barges in via submitTextPrompt BEFORE Turn A's promote returns!
        sessionA.submitTextPrompt("任务B")
        let turnBDispatched = await waitUntil { await mockTransport.formalSentTexts.count == 1 }
        XCTAssertTrue(turnBDispatched)

        // Now Turn A's suspended promote resumes after cancellation -> MUST call cancelPromotedSpeculativeResponse(id: specID)
        // and MUST NOT call un-scoped cancelResponse() or execute Turn A's buffered click!
        await mockTransport.releasePromote()
        let scopedCancelCalled = await waitUntil { await mockTransport.cancelledPromotedIDs == [specID] }
        XCTAssertTrue(scopedCancelCalled, "Cancelled promotion must call ID-scoped cancelPromotedSpeculativeResponse(id:)")
        let unscopedCancels = await mockTransport.cancelResponseCallCount
        XCTAssertEqual(unscopedCancels, 0, "Cancelled promotion must NEVER call un-scoped cancelResponse() that kills Turn B")
        XCTAssertEqual(clickedCount.value, 0, "Cancelled Turn A click must NEVER execute during Turn B")

        // Turn B completes cleanly (NOT stuck in .thinking!).
        sessionA.dispatchEventForTesting(.responseCreated)
        sessionA.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:完成B\n"))
        sessionA.dispatchEventForTesting(.responseDone)
        let turnBDone = await waitUntil {
            state.phase == .listening && state.floatingLabels.contains(where: { $0.text == "完成B" && !$0.isStreaming })
        }
        XCTAssertTrue(turnBDone)

        // Part B: Live promoted Turn A stream emitting stale events while Turn B is waiting on a slow screenshot
        // MUST drop Turn A's stale events cleanly and never execute them as Turn B's commands!
        let (stateB, cleanupB) = try makeIsolatedState()
        defer { cleanupB() }

        let recorder = TTFT4StreamRecorder()
        let slowCaptureGate = TTFT4ControlledStreamHandle()
        let delayNextCapture = TTFT4LockedBox(false)
        let movedCount = TTFT4LockedBox(0)
        let clickedCountB = TTFT4LockedBox(0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let sessionB = DesktopSession(
            state: stateB,
            config: cfg,
            realtime: responsesClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    if delayNextCapture.value {
                        delayNextCapture.value = false
                        _ = await slowCaptureGate.waitForTermination(timeoutSeconds: 2.0)
                    }
                    return frame
                },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                clickAction: { _, _, _, _ in clickedCountB.value += 1 },
                moveAction: { _ in movedCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        sessionB.activeDisplayIDProviderForTesting = { 401 }
        sessionB.frontmostWindowIDProviderForTesting = { _ in 101 }
        await sessionB.wireRealtimeEventsForTesting()

        stateB.isVoiceActive = true
        stateB.phase = .listening
        sessionB.dispatchEventForTesting(.speechStarted)
        sessionB.dispatchEventForTesting(.userTranscript("旧任务", isFinal: false))
        sessionB.dispatchEventForTesting(.speechStopped)
        let launchedSpecB = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(launchedSpecB)
        let rawSpecB = await recorder.handle(at: 0)
        let specHandleB = try XCTUnwrap(rawSpecB)
        await specHandleB.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_old_a\"}}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Promote Turn A (still streaming) and capture its exact bound responseGeneration `genA`.
        sessionB.dispatchEventForTesting(.userTranscript("旧任务", isFinal: true))
        let promotedA = await waitUntil { stateB.phase == .responding && sessionB.activeResponseGenerationForTesting != nil }
        XCTAssertTrue(promotedA)
        let genA = try XCTUnwrap(sessionB.activeResponseGenerationForTesting)

        // Now Turn B barges in while waiting on a slow screenshot capture!
        delayNextCapture.value = true
        sessionB.submitTextPrompt("新任务")
        let genB = try XCTUnwrap(sessionB.activeResponseGenerationForTesting)
        XCTAssertNotEqual(genA, genB)

        // Inject queued stale Turn A events carrying `genA` during Turn B capture -> deterministically dropped!
        sessionB.dispatchEventForTesting(.assistantTextDelta("click\n"), responseGeneration: genA)
        sessionB.dispatchEventForTesting(.error("stale turn A error"), responseGeneration: genA)
        sessionB.dispatchEventForTesting(.responseDone, responseGeneration: genA)
        XCTAssertEqual(clickedCountB.value, 0, "Stale Turn A delta carrying genA must NEVER execute during Turn B")
        XCTAssertNil(stateB.lastError, "Stale Turn A error carrying genA must NEVER fail Turn B")
        let oldCancelled = await specHandleB.waitForTermination()
        XCTAssertTrue(oldCancelled, "Superseded promoted Turn A stream must be cancelled immediately on Turn B barge-in")

        // Release Turn B's capture -> Turn B opens live streaming (`genB`)!
        await slowCaptureGate.markTerminated()
        let launchedTurnB = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(launchedTurnB)
        let rawTurnB = await recorder.handle(at: 1)
        let handleTurnB = try XCTUnwrap(rawTurnB)
        await handleTurnB.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_new_b\"}}\n\n")
        let turnBResponding = await waitUntil { stateB.phase == .responding }
        XCTAssertTrue(turnBResponding)

        // EVEN AFTER Turn B has ALREADY started streaming (`genB`), queued late Turn A events (`genA`)
        // arriving out of an AsyncStream/MainActor queue MUST STILL be dropped deterministically (no Task.yield()!).
        sessionB.dispatchEventForTesting(.assistantTextDelta("click\n"), responseGeneration: genA)
        sessionB.dispatchEventForTesting(.error("late queued turn A error"), responseGeneration: genA)
        sessionB.dispatchEventForTesting(.responseDone, responseGeneration: genA)
        XCTAssertEqual(clickedCountB.value, 0, "Late queued Turn A delta arriving AFTER Turn B started must NEVER execute")
        XCTAssertNil(stateB.lastError, "Late queued Turn A error arriving AFTER Turn B started must NEVER fail Turn B")

        // Turn B's own `genB` events execute and finish cleanly!
        await handleTurnB.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"move 200,200\\nstop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_new_b\",\"status\":\"completed\"}}\n\n" +
            "data: [DONE]\n\n"
        )
        await handleTurnB.finish()
        let turnBFinished = await waitUntil { movedCount.value == 1 && stateB.phase == .listening }
        XCTAssertTrue(turnBFinished)
        XCTAssertEqual(clickedCountB.value, 0)
        XCTAssertNil(stateB.lastError)
    }

    @MainActor
    func testResponseIncompleteOnPromotedStreamEmitsSingleTerminalEventAndRefusesAlreadyIncompleteSpeculative() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        // Configure keepText = false to also verify `discarded_preview` privacy redaction!
        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, keepTextOverride: false, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let movedCount = TTFT4LockedBox(0)
        let clickedCount = TTFT4LockedBox(0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft4-inc-promoted",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                clickAction: { _, _, _, _ in clickedCount.value += 1 },
                moveAction: { _ in movedCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        // Establish Turn 1 so we verify already-incomplete speculative leaves chain intact!
        session.submitTextPrompt("基线")
        let t1Launched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(t1Launched)
        let rawT1 = await recorder.handle(at: 0)
        let t1 = try XCTUnwrap(rawT1)
        await t1.yieldSSE(sseCompletedPayload(responseID: "resp_chain_ok", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await t1.finish()
        let t1Ready = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_chain_ok" && state.phase == .idle
        }
        XCTAssertTrue(t1Ready)

        // Subcase A: Speculative finishes with `response.incomplete` BEFORE Final -> MUST refuse promotion
        // (`speculative_incomplete`), keep `resp_chain_ok` untouched, and fall back cleanly!
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("点一下", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specALaunched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(specALaunched)
        let rawSpecA = await recorder.handle(at: 1)
        let specA = try XCTUnwrap(rawSpecA)
        await specA.yieldSSE(sseCompletedPayload(responseID: "resp_spec_inc", deltas: ["click"], incomplete: true))
        await specA.finish()
        try? await Task.sleep(nanoseconds: 50_000_000)

        session.dispatchEventForTesting(.userTranscript("点一下", isFinal: true))
        let fallbackLaunched = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(fallbackLaunched, "Already-incomplete speculative must refuse promotion and trigger fallback")
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(
            bodies[2]["previous_response_id"] as? String,
            "resp_chain_ok",
            "Refused incomplete speculative must NEVER corrupt healthy previous_response_id chain"
        )
        let rawFbA = await recorder.handle(at: 2)
        let fbA = try XCTUnwrap(rawFbA)
        await fbA.yieldSSE(sseCompletedPayload(responseID: "resp_fb_ok", deltas: ["ink text1 white 24 400,200:完成\n"]))
        await fbA.finish()
        let fbADone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(fbADone)
        XCTAssertEqual(clickedCount.value, 0)

        // Subcase B: Speculative is promoted while STILL STREAMING, then receives complete `"move 300,200\n"`
        // + truncated `"click"` + `response.incomplete` + EOF -> MUST emit ONLY `.responseIncomplete`
        // (ZERO duplicate `.error`!), execute `move`, discard `"click"`, and redact preview under `keepText == false`!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("移动一下", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specBLaunched = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(specBLaunched)
        let rawSpecB = await recorder.handle(at: 3)
        let specB = try XCTUnwrap(rawSpecB)
        await specB.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_prom_inc\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"move 300,200\\n\"}\n\n"
        )
        try? await Task.sleep(nanoseconds: 40_000_000)

        session.dispatchEventForTesting(.userTranscript("移动一下", isFinal: true))
        let movedExecuted = await waitUntil { movedCount.value == 1 }
        XCTAssertTrue(movedExecuted)

        // Now deliver truncated `"click"` + `response.incomplete` + EOF on the live promoted stream!
        await specB.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_prom_inc\",\"status\":\"incomplete\"}}\n\n" +
            "data: [DONE]\n\n"
        )
        await specB.finish()
        try? await Task.sleep(nanoseconds: 80_000_000)

        // ZERO spurious `.error` (`state.lastError == nil`), complete `move` executed, truncated `click` discarded!
        XCTAssertNil(state.lastError, "Promoted stream ending in response.incomplete must NOT emit a second .error at EOF")
        XCTAssertEqual(movedCount.value, 1)
        XCTAssertEqual(clickedCount.value, 0)

        // Finish continuation turn cleanly if `move` triggered one.
        if await waitUntil(timeoutSeconds: 0.5, condition: { await recorder.requestCount() == 5 }) {
            if let cont = await recorder.handle(at: 4) {
                await cont.yieldSSE(sseCompletedPayload(responseID: "resp_cont_stop", deltas: ["stop\n"]))
                await cont.finish()
                _ = await waitUntil { state.phase == .listening }
            }
        }

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertTrue(outcomes.contains(where: { ($0["reason"] as? String) == "speculative_incomplete" }))
        let discarded = try XCTUnwrap(records.first(where: { ($0["name"] as? String) == "response.incomplete_trailing_discarded" }))
        XCTAssertEqual(discarded["discarded_preview"] as? String, "<redacted:5>", "discarded_preview must redact when keepText == false")
    }

    @MainActor
    func testInterleavedUtteranceCancellationByItemIDDropsCancelledBWhileAllowingAAndProtectsActiveHUDFromLateEmpty() async throws {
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

        // Subcase A: Utterance A stops (`item_A`), Utterance B stops (`item_B`), user cancels ONLY B (`interrupt()`).
        // A's Final arrives first -> MUST EXECUTE A! B's Final arrives second -> MUST DROP B!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false, itemID: "item_A"))
        session.dispatchEventForTesting(.speechStopped)

        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("删掉文件", isFinal: false, itemID: "item_B"))
        session.dispatchEventForTesting(.speechStopped)

        // Cancel B! Only `item_B` is recorded in cancelledUtteranceIDs.
        session.interrupt()
        XCTAssertEqual(session.cancelledUtteranceIDsForTesting, Set(["item_B"]))

        // A's Final arrives first -> executes cleanly!
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true, itemID: "item_A"))
        let sentA = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sentA, "Uncancelled utterance A must execute even when B was cancelled")
        let textsAfterA = await transport.sentTexts
        XCTAssertTrue(textsAfterA[0].contains("打开日历"))

        // Finish turn A cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.responseDone)
        let doneA = await waitUntil { state.phase == .listening }
        XCTAssertTrue(doneA)

        // Cancelled B's Final arrives second -> MUST be dropped!
        session.dispatchEventForTesting(.userTranscript("删掉文件", isFinal: true, itemID: "item_B"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterCancelledB = await transport.sentTexts.count
        XCTAssertEqual(countAfterCancelledB, 1, "Cancelled utterance B must NEVER execute")
        XCTAssertTrue(session.cancelledUtteranceIDsForTesting.isEmpty)

        // Subcase B: Late empty `.completed` from older `item_old` while newer `item_new` is actively speaking
        // MUST NOT clear `item_new`'s live partial HUD!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: false, itemID: "item_new"))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)
        XCTAssertEqual(state.transcriptFeedback.text, "打开备忘录")

        session.dispatchEventForTesting(.userTranscript("", isFinal: true, itemID: "item_old"))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial, "Late empty completed from older item_old must NOT wipe active item_new HUD")
        XCTAssertEqual(state.transcriptFeedback.text, "打开备忘录")
    }

    @MainActor
    func testGeometryChangeWindowChangeAndMemoryRevisionRejectSpeculationWithZeroLiveMutationAndFreshFallback() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()

        let frame1280 = try makeSolidFrame(displayID: 401, screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440), imageWidth: 1280, imageHeight: 720)
        let frame960 = try makeSolidFrame(displayID: 401, screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080), imageWidth: 960, imageHeight: 540)
        let activeFrameBox = TTFT4LockedBox(frame1280)
        let captureCount = TTFT4LockedBox(0)
        let windowIDBox = TTFT4LockedBox<CGWindowID?>(101)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft4-readonly-guards",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                captureFrame: { _ in
                    captureCount.value += 1
                    return activeFrameBox.value
                },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in windowIDBox.value }
        await session.wireRealtimeEventsForTesting()

        // Turn 1 establishes synced 1280x720 geometry and `resp_geo_1`.
        session.submitTextPrompt("第一轮")
        let geoT1Launched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(geoT1Launched)
        let rawT1 = await recorder.handle(at: 0)
        let t1 = try XCTUnwrap(rawT1)
        await t1.yieldSSE(sseCompletedPayload(responseID: "resp_geo_1", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await t1.finish()
        let t1Done = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_geo_1" && state.phase == .idle
        }
        XCTAssertTrue(t1Done)
        let instructionsBeforeSpec = await responsesClient.conversationSnapshot().instructions

        // Subcase A: Geometry changes to 960x540 -> speculative launch MUST skip cleanly without mutating
        // live instructions or resetting `resp_geo_1`!
        state.isVoiceActive = true
        state.phase = .listening
        activeFrameBox.value = frame960
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开菜单", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        try? await Task.sleep(nanoseconds: 80_000_000)

        let reqCountAfterGeoSkip = await recorder.requestCount()
        let ridAfterGeoSkip = await responsesClient.currentServerResponseID()
        let instructionsAfterGeoSkip = await responsesClient.conversationSnapshot().instructions
        XCTAssertEqual(reqCountAfterGeoSkip, 1, "Geometry mismatch must skip speculation cleanly")
        XCTAssertEqual(ridAfterGeoSkip, "resp_geo_1", "Skipped speculation must NEVER reset server response chain")
        XCTAssertEqual(instructionsAfterGeoSkip, instructionsBeforeSpec, "Skipped speculation must NEVER mutate live instructions")

        // Restore matching 1280x720 geometry for Subcases B & C.
        activeFrameBox.value = frame1280

        // Subcase B: Same-app windowID changes (101 -> 202) before Final -> rejects with `"window_changed"`
        // and forces a FRESH screenshot capture on fallback (does NOT reuse stale pre-switch prewarmedFrame!).
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开窗口操作", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specBStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(specBStarted)
        let rawSpecB = await recorder.handle(at: 1)
        let specB = try XCTUnwrap(rawSpecB)
        let capturesBeforeSwitch = captureCount.value

        windowIDBox.value = 202
        session.dispatchEventForTesting(.userTranscript("打开窗口操作", isFinal: true))
        let specBCancelled = await specB.waitForTermination()
        XCTAssertTrue(specBCancelled)
        let fbBStarted = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(fbBStarted)
        XCTAssertGreaterThan(captureCount.value, capturesBeforeSwitch, "Fallback after window switch must capture a fresh post-switch frame")
        let rawFbB = await recorder.handle(at: 2)
        let fbB = try XCTUnwrap(rawFbB)
        await fbB.yieldSSE(sseCompletedPayload(responseID: "resp_fb_win", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fbB.finish()
        let fbBDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(fbBDone)

        // Subcase C: Memory revision changes (`state.onMemoryCleared?()`) during speculation -> rejects with `"memory_changed"`!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("读取记忆", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specCStarted = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(specCStarted)
        let rawSpecC = await recorder.handle(at: 3)
        let specC = try XCTUnwrap(rawSpecC)
        let capturesBeforeMemChange = captureCount.value

        state.onMemoryCleared?()
        session.dispatchEventForTesting(.userTranscript("读取记忆", isFinal: true))
        let specCCancelled = await specC.waitForTermination()
        XCTAssertTrue(specCCancelled)
        let fbCStarted = await waitUntil { await recorder.requestCount() == 5 }
        XCTAssertTrue(fbCStarted)
        XCTAssertGreaterThan(captureCount.value, capturesBeforeMemChange, "Fallback after memory mutation must capture fresh state")
        let rawFbC = await recorder.handle(at: 4)
        let fbC = try XCTUnwrap(rawFbC)
        await fbC.yieldSSE(sseCompletedPayload(responseID: "resp_fb_mem", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fbC.finish()
        let fbCDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(fbCDone)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let skipped = records.filter { ($0["name"] as? String) == "speculative.skipped" }
        XCTAssertTrue(skipped.contains(where: { ($0["reason"] as? String) == "geometry_changed" }))
        let missReasons = records
            .filter { ($0["name"] as? String) == "speculative.outcome" }
            .compactMap { $0["reason"] as? String }
        XCTAssertEqual(missReasons, ["window_changed", "memory_changed"])
    }

    func testPromoteSpeculativeAfterItemWatermarkCompactionStillRollsBackOnCancelAndNormalPrematureEOFSurfacesError() async throws {
        let cfg = makeTestEnvConfig()
        let recorder = TTFT4StreamRecorder()
        let errorCollector = TTFT4LockedBox<[String]>([])

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft4-compact-rollback",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        await client.setEventHandler { event in
            if case .error(let msg) = event {
                errorCollector.value.append(msg)
            }
        }

        // Populate 159 committed items so the very next appended user item hits the 160 -> 82 item watermark trim!
        for i in 0..<159 {
            try await client.sendUserText("msg_\(i)", attachedJPEG: nil, triggerResponse: false)
        }
        // Commit them via a real completed turn? Even simpler: 158 unsent + 1 completed turn = 160 -> let's make 157 + 1 completed turn (2 items) = 159 items!
        await client.resetConversation(rotateCacheKey: false)
        for i in 0..<157 {
            try await client.sendUserText("hist_\(i)", attachedJPEG: nil, triggerResponse: false)
        }
        let turnTask = Task {
            try await client.sendUserText("hist_157", attachedJPEG: nil, triggerResponse: true)
        }
        let seedStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(seedStarted)
        let rawSeedHandle = await recorder.handle(at: 0)
        let seedHandle = try XCTUnwrap(rawSeedHandle)
        await seedHandle.yieldSSE(sseCompletedPayload(responseID: "resp_seed_159", deltas: ["ok\n"]))
        await seedHandle.finish()
        try await turnTask.value

        let countBeforeSpec = await client.conversationSnapshot().items.count
        XCTAssertEqual(countBeforeSpec, 159, "Expected exactly 159 committed items prior to watermark trigger")

        // Launch speculative turn #160 (will trigger 160 -> 82 trim upon promote!), promote while still streaming, then cancel!
        let rawSpecID = await client.startSpeculativeResponse("spec_160", attachedJPEG: nil)
        let specID = try XCTUnwrap(rawSpecID)
        let spec160Started = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(spec160Started)
        let rawSpecHandle = await recorder.handle(at: 1)
        let specHandle = try XCTUnwrap(rawSpecHandle)
        await specHandle.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_160\"}}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        let promoteResult = await client.promoteSpeculativeResponse(id: specID)
        guard case .promoted(let promotedSnap) = promoteResult,
              let promotedGen = promotedSnap.responseGeneration else {
            return XCTFail("Expected promotion to succeed")
        }
        client.confirmPromotedSpeculativeAdoption(
            responseGeneration: promotedGen,
            turn: 1,
            round: 1,
            callID: "t001-r01"
        )
        let countAfterPromote = await client.conversationSnapshot().items.count
        XCTAssertEqual(countAfterPromote, 82, "Item #160 must compact window to 82 items")

        // Cancelling the adopted promoted in-flight stream MUST roll back the newly appended user turn (82 -> 81)!
        await client.cancelPromotedSpeculativeResponse(id: specID)
        let countAfterRollback = await client.conversationSnapshot().items.count
        XCTAssertEqual(countAfterRollback, 81, "turnStartIndex computed after trim must roll back the unsynced user turn on cancel")

        // Also verify normal stream premature EOF (no response.completed/incomplete/error) surfaces .error cleanly!
        let eofTask = Task {
            try await client.sendUserText("eof_test", attachedJPEG: nil, triggerResponse: true)
        }
        let eofStarted = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(eofStarted)
        let rawEOFHandle = await recorder.handle(at: 2)
        let eofHandle = try XCTUnwrap(rawEOFHandle)
        await eofHandle.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_eof\"}}\n\n")
        await eofHandle.finish()
        try await eofTask.value
        let sawEOFError = await waitUntil { !errorCollector.value.isEmpty }
        XCTAssertTrue(sawEOFError, "Normal stream hitting EOF without terminal event must emit .error so UI never hangs")
    }

    // MARK: - 10. Round-2 Delta Review Regressions

    @MainActor
    func testLatePartialFromStoppedUtteranceANeverOverwritesActiveUtteranceIDForB() async throws {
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

        // Subcase 1: Both A (`item_A`) and B (`item_B`) stopped speaking; late partial from A arrives BEFORE user cancels B.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false, itemID: "item_A"))
        session.dispatchEventForTesting(.speechStopped)

        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("删掉全部文件", isFinal: false, itemID: "item_B"))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(session.activeUtteranceIDForTesting, "item_B")

        // Late partials from older stopped `item_A` MUST NOT overwrite `activeUtteranceID` (`item_B`) or B's HUD!
        session.dispatchEventForTesting(.userTranscript("打开日历晚到", isFinal: false, itemID: "item_A"))
        session.dispatchEventForTesting(.stablePartialTranscript("打开日历晚到", itemID: "item_A"))
        XCTAssertEqual(session.activeUtteranceIDForTesting, "item_B", "Late partial from superseded item_A must NEVER overwrite item_B")
        XCTAssertEqual(state.transcriptFeedback.text, "删掉全部文件")

        // User cancels B -> MUST record `item_B` (NOT `item_A`)!
        session.interrupt()
        XCTAssertEqual(session.cancelledUtteranceIDsForTesting, Set(["item_B"]))

        // A's Final arrives -> EXECUTES A!
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true, itemID: "item_A"))
        let sentA = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sentA)
        let textsAfterA = await transport.sentTexts
        XCTAssertTrue(textsAfterA[0].contains("打开日历"))

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.responseDone)
        let doneA = await waitUntil { state.phase == .listening }
        XCTAssertTrue(doneA)

        // Cancelled B's Final arrives -> DROPPED!
        session.dispatchEventForTesting(.userTranscript("删掉全部文件", isFinal: true, itemID: "item_B"))
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countAfterB = await transport.sentTexts.count
        XCTAssertEqual(countAfterB, 1, "Cancelled item_B must NOT execute even after late item_A partial")

        // Subcase 2: Even when A produced NO partial before stopping, once B stops with `item_B2`,
        // a late partial from unknown `item_A2` MUST NOT overwrite locked `activeUtteranceID` (`item_B2`)!
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("取消目标B2", isFinal: false, itemID: "item_B2"))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(session.activeUtteranceIDForTesting, "item_B2")

        session.dispatchEventForTesting(.userTranscript("晚到A2", isFinal: false, itemID: "item_A2"))
        XCTAssertEqual(session.activeUtteranceIDForTesting, "item_B2", "Locked stopped utterance B2 must ignore late partial from A2")
    }

    @MainActor
    func testSimultaneousTextMismatchAndWindowSwitchForcesFreshFallbackCapture() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let captureCount = TTFT4LockedBox(0)
        let windowIDBox = TTFT4LockedBox<CGWindowID?>(101)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft4-mismatch-plus-window",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                captureFrame: { _ in
                    captureCount.value += 1
                    return frame
                },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in windowIDBox.value }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // 1. Speech starts (prewarms frame #1 under window 101) -> partial `"打开日历"` -> speechStopped launches speculative.
        session.dispatchEventForTesting(.speechStarted)
        let prewarmedDone = await waitUntil { captureCount.value >= 1 }
        XCTAssertTrue(prewarmedDone)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        let specLaunched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specLaunched)
        let rawSpec = await recorder.handle(at: 0)
        let specHandle = try XCTUnwrap(rawSpec)
        let capturesBeforeFinal = captureCount.value

        // 2. Simultaneously switch window (101 -> 202) AND deliver mismatched Final `"打开备忘录"`!
        windowIDBox.value = 202
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true))

        let specCancelled = await specHandle.waitForTermination()
        XCTAssertTrue(specCancelled)
        let fallbackLaunched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(fallbackLaunched)
        XCTAssertGreaterThan(
            captureCount.value,
            capturesBeforeFinal,
            "Simultaneous text mismatch + window switch must STILL invalidate stale speechOnset and capture a fresh frame"
        )

        let rawFb = await recorder.handle(at: 1)
        let fbHandle = try XCTUnwrap(rawFb)
        await fbHandle.yieldSSE(sseCompletedPayload(responseID: "resp_fresh_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fbHandle.finish()
        let fbDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(fbDone)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0]["hit"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["reason"] as? String, "window_changed")
    }

    func testRealtimeTransportExistentialDeliversNonNilResponseGenerationThroughResponsesResponsesAndResponsesVoiceDirect() async throws {
        let cfg = makeTestEnvConfig()
        let recorder = TTFT4StreamRecorder()

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft4-gen-witness",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        // 1. Direct `ResponsesClient` erased to `any RealtimeTransport` existential MUST dispatch
        // to the concrete `async` witness (never the default extension that drops generation to nil).
        let directExistential: any RealtimeTransport = responsesClient
        let directCaptured = TTFT4LockedBox<[(String, UInt64?)]>([])
        await directExistential.setVersionedEventHandler { event, gen in
            switch event {
            case .responseCreated:
                directCaptured.value.append(("created", gen))
            case .assistantTextDelta:
                directCaptured.value.append(("delta", gen))
            case .responseDone, .responseTerminal:
                directCaptured.value.append(("done", gen))
            default:
                break
            }
        }
        let directGen = try XCTUnwrap(directExistential.reserveResponseGeneration())
        let directTask = Task {
            try await directExistential.sendUserText(
                "direct gen check",
                attachedImages: [],
                triggerResponse: true,
                responseGeneration: directGen
            )
        }
        let directReqStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(directReqStarted)
        let rawDirectHandle = await recorder.handle(at: 0)
        let directHandle = try XCTUnwrap(rawDirectHandle)
        await directHandle.yieldSSE(sseCompletedPayload(responseID: "resp_direct_gen", deltas: ["ok\n"]))
        await directHandle.finish()
        try await directTask.value

        XCTAssertEqual(directCaptured.value.count, 3)
        XCTAssertTrue(
            directCaptured.value.allSatisfy { $0.1 == directGen },
            "ResponsesClient via RealtimeTransport existential must tag every response event with exact non-nil directGen (\(directGen)), got \(directCaptured.value)"
        )

        // 2. Production `ResponsesVoiceDirectTransport` erased to `any RealtimeTransport` existential MUST preserve
        // exact non-nil `responseGeneration` for BOTH formal turns and live post-promote speculative streams.
        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: TelemetryLogger(enabledOverride: false)
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(enabledOverride: false),
            transcriptionClient: sttClient,
            responsesClient: responsesClient
        )
        let compositeExistential: any RealtimeTransport = composite
        let compositeCaptured = TTFT4LockedBox<[(String, UInt64?)]>([])
        await compositeExistential.setVersionedEventHandler { event, gen in
            switch event {
            case .responseCreated:
                compositeCaptured.value.append(("created", gen))
            case .assistantTextDelta:
                compositeCaptured.value.append(("delta", gen))
            case .responseDone, .responseTerminal:
                compositeCaptured.value.append(("done", gen))
            default:
                break
            }
        }
        try await compositeExistential.connect()

        // 2a. Formal turn via `ResponsesVoiceDirectTransport` existential.
        let formalGen = try XCTUnwrap(compositeExistential.reserveResponseGeneration())
        XCTAssertNotEqual(formalGen, directGen)
        let formalTask = Task {
            try await compositeExistential.sendUserText(
                "composite formal gen check",
                attachedImages: [],
                triggerResponse: true,
                responseGeneration: formalGen
            )
        }
        let formalReqStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(formalReqStarted)
        let rawFormalHandle = await recorder.handle(at: 1)
        let formalHandle = try XCTUnwrap(rawFormalHandle)
        await formalHandle.yieldSSE(sseCompletedPayload(responseID: "resp_comp_formal", deltas: ["hello\n"]))
        await formalHandle.finish()
        try await formalTask.value

        let gotFormalEvents = await waitUntil { compositeCaptured.value.count == 3 }
        XCTAssertTrue(gotFormalEvents)
        XCTAssertTrue(
            compositeCaptured.value.allSatisfy { $0.1 == formalGen },
            "ResponsesVoiceDirectTransport formal turn must deliver exact non-nil formalGen (\(formalGen)), got \(compositeCaptured.value)"
        )

        // 2b. Live post-promote speculative stream via `ResponsesVoiceDirectTransport` existential.
        compositeCaptured.value.removeAll()
        let rawSpecID = await compositeExistential.startSpeculativeResponse("spec gen check", attachedImages: [])
        let specID = try XCTUnwrap(rawSpecID)
        let specReqStarted = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(specReqStarted)
        let rawSpecHandle = await recorder.handle(at: 2)
        let specHandle = try XCTUnwrap(rawSpecHandle)
        await specHandle.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_comp_spec\"}}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        let promoteResult = await compositeExistential.promoteSpeculativeResponse(id: specID)
        guard case .promoted(let snapshot) = promoteResult else {
            return XCTFail("Expected speculative promotion to succeed")
        }
        let promotedGen = try XCTUnwrap(snapshot.responseGeneration)
        XCTAssertGreaterThan(promotedGen, formalGen)

        await specHandle.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"live\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_comp_spec\",\"status\":\"completed\"}}\n\n" +
            "data: [DONE]\n\n"
        )
        await specHandle.finish()

        let gotPromotedLiveEvents = await waitUntil { compositeCaptured.value.count == 2 }
        XCTAssertTrue(gotPromotedLiveEvents)
        XCTAssertTrue(
            compositeCaptured.value.allSatisfy { $0.1 == promotedGen },
            "Live post-promote events through ResponsesVoiceDirectTransport must carry exact non-nil promotedGen (\(promotedGen)), got \(compositeCaptured.value)"
        )
    }

    // MARK: - 11. TTFT-4.1 One Commit, One Bet & Issue #99 / Post-Await Fail-Closed Regressions

    @MainActor
    func testTTFT41StablePartialAThenSpeechStoppedBThenFinalCLaunchesOnceCountsSingleStrikeWithoutCooldown() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let clock = TTFT4FakeClock(start: 3000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-abc-single-bet",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { clock.now }
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // 1. stablePartial A ("打开日") MUST NOT launch any speculative request.
        let nearField = SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.04, speechDurationMs: 360, frameCount: 18)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.userTranscript("打开日", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.stablePartialTranscript("打开日", utteranceMetrics: nearField), telemetryUtteranceID: "u001")
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterStableA = await recorder.requestCount()
        XCTAssertEqual(countAfterStableA, 0, "stablePartial A must NEVER launch an LLM request")
        XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting)

        // 2. Partial updates to B ("打开日历"), then speechStopped commits -> launches SOLE speculative bet B.
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")
        let specBStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specBStarted, "speechStopped B must launch exactly 1 speculative request")
        let rawSpecB = await recorder.handle(at: 0)
        let specBHandle = try XCTUnwrap(rawSpecB)
        let specBodies = try await recorder.decodedBodies()
        let specBPayload = String(decoding: try JSONSerialization.data(withJSONObject: specBodies[0]), as: UTF8.self)
        XCTAssertTrue(specBPayload.contains("打开日历"), "Speculative bet must use commit-time partial B")

        // 3. Final C ("打开备忘录") mismatches B -> cancels B, counts ONLY 1 strike, does NOT trip 35s cooldown!
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true), telemetryUtteranceID: "u001")
        let specBCancelled = await specBHandle.waitForTermination()
        XCTAssertTrue(specBCancelled)
        let fallbackCStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(fallbackCStarted)
        let rawFallbackC = await recorder.handle(at: 1)
        let fallbackC = try XCTUnwrap(rawFallbackC)
        await fallbackC.yieldSSE(sseCompletedPayload(responseID: "resp_c", deltas: ["ink text1 white 24 400,200:完成C\n"]))
        await fallbackC.finish()
        let turnCDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(turnCDone)

        XCTAssertEqual(session.speculativeMismatchStreak, 1, "Single utterance A->B->C must count at most 1 strike")
        XCTAssertNil(session.speculativeMismatchCooldownUntil, "Single utterance mismatch must NEVER trip 35s cooldown")

        // 4. Verify next independent utterance u002 STILL launches speculation immediately (not self-locked!).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: false), telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")
        let specU2Started = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(specU2Started, "Next utterance must still speculate when streak == 1")
        let rawSpecU2 = await recorder.handle(at: 2)
        let specU2 = try XCTUnwrap(rawSpecU2)
        await specU2.yieldSSE(sseCompletedPayload(responseID: "resp_u2", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await specU2.finish()
        session.dispatchEventForTesting(.userTranscript("打开计算器。", isFinal: true), telemetryUtteranceID: "u002")
        let turnU2Done = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_u2" && state.phase == .listening && !session.isCommandRunnerActive
        }
        XCTAssertTrue(turnU2Done)
        XCTAssertEqual(session.speculativeMismatchStreak, 0)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(outcomes[0]["hit"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["reason"] as? String, "text_mismatch")
        XCTAssertEqual(outcomes[0]["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcomes[0]["request_dispatched"] as? Bool, true)
        XCTAssertEqual(outcomes[0]["utterance_id"] as? String, "u001")
        XCTAssertEqual(outcomes[1]["hit"] as? Bool, true)
        XCTAssertEqual(outcomes[1]["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcomes[1]["request_dispatched"] as? Bool, true)
        XCTAssertEqual(outcomes[1]["utterance_id"] as? String, "u002")
    }

    @MainActor
    func testTTFT41DuplicateSpeechStoppedOnSameUtteranceNeverRelaunchesOrDoubleCounts() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-dup-stopped",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // Subcase A: Duplicate speechStopped on u001 (even with revised partial) must NOT cancel, relaunch, or double-strike!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")
        let firstBetLaunched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(firstBetLaunched)
        let rawFirstHandle = await recorder.handle(at: 0)
        let firstHandle = try XCTUnwrap(rawFirstHandle)

        // Revise partial and fire a duplicate `.speechStopped` for the SAME utterance u001!
        session.dispatchEventForTesting(.userTranscript("打开设置", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")
        try? await Task.sleep(nanoseconds: 60_000_000)

        let countAfterDup = await recorder.requestCount()
        XCTAssertEqual(countAfterDup, 1, "Duplicate speechStopped on same utterance must NOT launch a second speculative request")
        let terminatedEarly = await firstHandle.terminated
        XCTAssertFalse(terminatedEarly, "Duplicate speechStopped must NOT cancel the first in-flight bet")
        XCTAssertEqual(session.speculativeMismatchStreak, 0, "Duplicate speechStopped must NOT increment mismatch streak")

        // Final mismatches -> ONLY 1 strike, NO cooldown!
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true), telemetryUtteranceID: "u001")
        let firstCancelled = await firstHandle.waitForTermination()
        XCTAssertTrue(firstCancelled)
        let fbStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(fbStarted)
        let rawFb = await recorder.handle(at: 1)
        let fb = try XCTUnwrap(rawFb)
        await fb.yieldSSE(sseCompletedPayload(responseID: "resp_dup_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fb.finish()
        let doneA = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneA)
        XCTAssertEqual(session.speculativeMismatchStreak, 1)
        XCTAssertNil(session.speculativeMismatchCooldownUntil)

        // Subcase B: Duplicate speechStopped on u002 followed by matching Final promotes original single bet!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: false), telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")
        let secondBetLaunched = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(secondBetLaunched)
        let rawSecondHandle = await recorder.handle(at: 2)
        let secondHandle = try XCTUnwrap(rawSecondHandle)
        await secondHandle.yieldSSE(sseCompletedPayload(responseID: "resp_dup_hit", deltas: ["ink text1 white 24 400,200:命中\n"]))
        await secondHandle.finish()

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("打开计算器。", isFinal: true), telemetryUtteranceID: "u002")
        let doneB = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_dup_hit" && state.phase == .listening && !session.isCommandRunnerActive
        }
        XCTAssertTrue(doneB)
        let finalReqCount = await recorder.requestCount()
        XCTAssertEqual(finalReqCount, 3, "Duplicate speechStopped must still allow the original bet to promote with zero fallback")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let dupSkips = records.filter {
            ($0["name"] as? String) == "speculative.skipped" && ($0["reason"] as? String) == "duplicate_utterance"
        }
        XCTAssertEqual(dupSkips.count, 2)
        XCTAssertEqual(dupSkips.compactMap { $0["utterance_id"] as? String }, ["u001", "u002"])
        XCTAssertTrue(dupSkips.allSatisfy { ($0["trigger_source"] as? String) == "speech_stopped" })
        XCTAssertTrue(dupSkips.allSatisfy { ($0["request_dispatched"] as? Bool) == false })
    }

    @MainActor
    func testTTFT41AllSpeculativeSkippedPathsCarryUtteranceIDTriggerSourceAndRequestDispatchedFalse() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let clock = TTFT4FakeClock(start: 4000.0)
        let gate = ResponsesRateLimitGate(clock: { clock.now })

        let frame1280 = try makeSolidFrame(displayID: 401, screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440), imageWidth: 1280, imageHeight: 720)
        let frame960 = try makeSolidFrame(displayID: 401, screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080), imageWidth: 960, imageHeight: 540)
        let activeFrameBox = TTFT4LockedBox(frame1280)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-skip-uid-audit",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            },
            rateLimitGate: gate
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in activeFrameBox.value },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.monotonicNowProvider = { clock.now }
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        // Seed Turn 1 so Tier-1 geometry (1280x720) is synced.
        session.submitTextPrompt("基线")
        let t1Started = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(t1Started)
        let rawT1 = await recorder.handle(at: 0)
        let t1 = try XCTUnwrap(rawT1)
        await t1.yieldSSE(sseCompletedPayload(responseID: "resp_seed", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await t1.finish()
        let t1Done = await waitUntil { state.phase == .idle && !session.isCommandRunnerActive }
        XCTAssertTrue(t1Done)

        state.isVoiceActive = true
        state.phase = .listening

        // 1) A deferred prefix now participates in the speculative request, but stays unconsumed until adoption.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_defer_a")
        session.dispatchEventForTesting(.userTranscript("先打开", isFinal: false, itemID: "item_defer_a"), telemetryUtteranceID: "u_defer_a")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_defer_a")
        let deferSpecLaunched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(deferSpecLaunched)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_defer_b")
        // Late Final for u_defer_a buffers into unactedVoiceBuffer!
        session.dispatchEventForTesting(.userTranscript("先打开日历", isFinal: true, itemID: "item_defer_a"), telemetryUtteranceID: "u_defer_a")
        session.dispatchEventForTesting(.userTranscript("再新建日程", isFinal: false, itemID: "item_defer_b"), telemetryUtteranceID: "u_defer_b")
        let beforeStop = session.unactedVoiceBuffer
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_defer_b")
        let composed = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(composed)
        XCTAssertEqual(session.unactedVoiceBuffer, beforeStop)
        XCTAssertEqual(beforeStop.retainedUtteranceIDs, ["u_defer_a"])
        // Clear deferred buffer & pending awaiting state cleanly before exercising subsequent skip paths.
        session.interrupt(playCue: false)
        session.dispatchEventForTesting(.userTranscript("再新建日程", isFinal: true, itemID: "item_defer_b"), telemetryUtteranceID: "u_defer_b")
        let deferCleared = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(deferCleared)

        // 2) `display_transition` skip path (multiDisplayCoordinator holding display switch frames).
        _ = session.multiDisplayCoordinator.routeMove(
            compositePoint: .zero,
            target: .mainView(displayID: 502, localPicturePoint: .zero),
            hasHeldInputs: false
        )
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_disp")
        session.dispatchEventForTesting(.userTranscript("切屏点击", isFinal: false), telemetryUtteranceID: "u_disp")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_disp")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_disp")
        // Release display transition fence back to normal state.
        _ = session.multiDisplayCoordinator.acceptFrame(displayID: 502)

        // 3) `geometry_changed` skip path (960x540 vs synced 1280x720).
        activeFrameBox.value = frame960
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_geo")
        session.dispatchEventForTesting(.userTranscript("几何变化", isFinal: false), telemetryUtteranceID: "u_geo")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_geo")
        try? await Task.sleep(nanoseconds: 80_000_000)
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_geo")
        activeFrameBox.value = frame1280

        // 4) `text_mismatch_cooldown` (exact Issue #99 repro!) + `duplicate_utterance` skip paths.
        var expectedReqs = await recorder.requestCount()
        for idx in 1...2 {
            let uid = "u_mis_\(idx)"
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.userTranscript("预览\(idx)", isFinal: false), telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
            expectedReqs += 1
            let specOk = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(specOk)
            if idx == 1 {
                // Duplicate `.speechStopped` on u_mis_1 triggers `duplicate_utterance` with utterance_id!
                session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
            }
            session.dispatchEventForTesting(.userTranscript("修正\(idx)", isFinal: true), telemetryUtteranceID: uid)
            expectedReqs += 1
            let fbOk = await waitUntil { await recorder.requestCount() == expectedReqs }
            XCTAssertTrue(fbOk)
            let rawFb = await recorder.handle(at: expectedReqs - 1)
            let fb = try XCTUnwrap(rawFb)
            await fb.yieldSSE(sseCompletedPayload(responseID: "resp_mis_\(idx)", deltas: ["ink text1 white 24 400,200:ok\n"]))
            await fb.finish()
            let turnDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(turnDone)
        }
        // Now streak == 2 -> u_cool MUST skip with `text_mismatch_cooldown` carrying `utterance_id: "u_cool"`!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_cool")
        session.dispatchEventForTesting(.userTranscript("冷却期间", isFinal: false), telemetryUtteranceID: "u_cool")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_cool")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_cool")

        // Advance past text_mismatch cooldown, then test 5) `rate_limit_cooldown` skip path!
        clock.advance(ms: 36_000)
        gate.arm(retryAfter: 35)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_rl")
        session.dispatchEventForTesting(.userTranscript("限流期间", isFinal: false), telemetryUtteranceID: "u_rl")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_rl")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_rl")
        clock.advance(ms: 36_000)

        // 6) `image_budget` skip path (`activeImageCount >= 8` on ResponsesClient).
        let currentCount = await responsesClient.conversationSnapshot().retainedScreenshotCount
        let neededImages = max(0, 8 - currentCount)
        for i in 0..<neededImages {
            try await responsesClient.sendUserText("img_\(i)", attachedJPEG: Data([0xAA]), triggerResponse: false)
        }
        XCTAssertEqual(responsesClient.speculativeSkipReason, "image_budget")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_img")
        session.dispatchEventForTesting(.userTranscript("图片超限", isFinal: false), telemetryUtteranceID: "u_img")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_img")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_img")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let skipped = records.filter { ($0["name"] as? String) == "speculative.skipped" }

        XCTAssertFalse(skipped.contains { $0["utterance_id"] as? String == "u_defer_b" })
        let expectedPairs: [(String, String)] = [
            ("display_transition", "u_disp"),
            ("geometry_changed", "u_geo"),
            ("duplicate_utterance", "u_mis_1"),
            ("text_mismatch_cooldown", "u_cool"),
            ("rate_limit_cooldown", "u_rl"),
            ("image_budget", "u_img"),
        ]
        for (reason, expectedUID) in expectedPairs {
            let match = skipped.first { ($0["reason"] as? String) == reason }
            let record = try XCTUnwrap(match, "Expected speculative.skipped record for reason=\(reason)")
            XCTAssertEqual(record["utterance_id"] as? String, expectedUID, "reason=\(reason) must carry exact utterance_id")
            XCTAssertEqual(record["trigger_source"] as? String, "speech_stopped", "reason=\(reason) must carry trigger_source")
            XCTAssertEqual(record["request_dispatched"] as? Bool, false, "reason=\(reason) must carry request_dispatched=false")
        }
        // Global invariant: ZERO `speculative.skipped` event may omit `utterance_id`!
        for record in skipped {
            let uid = record["utterance_id"] as? String
            XCTAssertFalse((uid ?? "").isEmpty, "Every speculative.skipped event must carry non-empty utterance_id: \(record)")
            XCTAssertEqual(record["trigger_source"] as? String, "speech_stopped")
            XCTAssertEqual(record["request_dispatched"] as? Bool, false)
        }
    }

    @MainActor
    func testTTFT41PreDispatchCancellationLogsRequestDispatchedFalseAndDoesNotIncrementMismatchStreak() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let captureGate = TTFT4ControlledStreamHandle()
        let blockCapture = TTFT4LockedBox(true)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-predispatch-cancel",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                captureFrame: { _ in
                    if blockCapture.value {
                        _ = await captureGate.waitForTermination(timeoutSeconds: 2.0)
                    }
                    return frame
                },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // Launch speculation while capture is blocked -> HTTP has NOT been dispatched yet!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_pre")
        session.dispatchEventForTesting(.userTranscript("预览文本", isFinal: false), telemetryUtteranceID: "u_pre")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_pre")
        XCTAssertTrue(session.hasPendingSpeculativeTurnForTesting)

        // Deliver mismatched Final BEFORE speculative launch dispatches HTTP!
        blockCapture.value = false
        await captureGate.markTerminated()
        session.dispatchEventForTesting(.userTranscript("完全不同的最终文本", isFinal: true), telemetryUtteranceID: "u_pre")

        let fallbackStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(fallbackStarted, "Only the single fallback HTTP request should ever be dispatched")
        let rawFb = await recorder.handle(at: 0)
        let fb = try XCTUnwrap(rawFb)
        await fb.yieldSSE(sseCompletedPayload(responseID: "resp_pre_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fb.finish()
        let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(done)

        // Pre-dispatch mismatch MUST NOT increment speculativeMismatchStreak!
        XCTAssertEqual(session.speculativeMismatchStreak, 0)
        XCTAssertNil(session.speculativeMismatchCooldownUntil)
        let totalReqs = await recorder.requestCount()
        XCTAssertEqual(totalReqs, 1)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0]["hit"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["reason"] as? String, "text_mismatch")
        XCTAssertEqual(outcomes[0]["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcomes[0]["request_dispatched"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["utterance_id"] as? String, "u_pre")
    }

    @MainActor
    func testTTFT41PostAwaitPromoteFocusSwitchFailsClosedRollsBackAndFallsBackWithoutReplay() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let frame = try makeSolidFrame(displayID: 401)
        let clickedCount = TTFT4LockedBox(0)
        let frontBox = TTFT4LockedBox(AppIdentity(name: "AppA", bundleID: "com.example.appa", pid: 401))
        let mockTransport = TTFT4SuspendedPromoteMockTransport()

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: mockTransport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { frontBox.value },
                clickAction: { _, _, _, _ in clickedCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        state.isVoiceActive = true
        state.phase = .listening

        // 1. Launch speculative turn under AppA (pid=401), then deliver matching Final so promote suspends.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_post_await")
        session.dispatchEventForTesting(.userTranscript("点一下按钮", isFinal: false), telemetryUtteranceID: "u_post_await")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_post_await")
        let specStarted = await waitUntil { await mockTransport.startedSpeculativeIDs.count == 1 }
        XCTAssertTrue(specStarted)
        let firstSpecID = await mockTransport.startedSpeculativeIDs.first
        let specID = try XCTUnwrap(firstSpecID)

        session.dispatchEventForTesting(.userTranscript("点一下按钮。", isFinal: true), telemetryUtteranceID: "u_post_await")
        await mockTransport.waitUntilPromoteEntered()

        // 2. Focus switches to AppB (pid=909) DURING the `await realtime.promoteSpeculativeResponse(id:)` gap!
        frontBox.value = AppIdentity(name: "AppB", bundleID: "com.example.appb", pid: 909)
        await mockTransport.releasePromote()

        // 3. Fail-closed verification: MUST cancel promoted response, execute ZERO buffered clicks on AppB,
        //    and fall back to formal submitPrompt targeting fresh post-switch context!
        let rolledBackAndFellBack = await waitUntil {
            let cancelled = await mockTransport.cancelledPromotedIDs
            let sent = await mockTransport.formalSentTexts
            return cancelled == [specID] && sent.count == 1
        }
        XCTAssertTrue(rolledBackAndFellBack, "Post-await focus switch must cancel promoted speculative turn and fall back")
        XCTAssertEqual(clickedCount.value, 0, "Buffered speculative click must NEVER replay onto AppB after focus switch")
        let formalTexts = await mockTransport.formalSentTexts
        XCTAssertTrue(formalTexts[0].contains("AppB"), "Fallback prompt must target fresh post-switch AppB")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0]["hit"] as? Bool, false)
        XCTAssertEqual(outcomes[0]["reason"] as? String, "frontmost_changed")
        XCTAssertEqual(outcomes[0]["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(outcomes[0]["request_dispatched"] as? Bool, true)
        XCTAssertEqual(outcomes[0]["utterance_id"] as? String, "u_post_await")

        // Subcase B (P1-5): `.failed` branch when focus switched during `await promoteSpeculativeResponse`
        // MUST invalidate stale onset and capture fresh AppC context instead of reusing AppB's onset!
        session.interrupt(playCue: false)
        await mockTransport.setNextPromoteFailureReason("speculative_failed")
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_post_fail")
        session.dispatchEventForTesting(.userTranscript("刷新页面", isFinal: false), telemetryUtteranceID: "u_post_fail")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_post_fail")
        let spec2Started = await waitUntil { await mockTransport.startedSpeculativeIDs.count == 2 }
        XCTAssertTrue(spec2Started)
        session.dispatchEventForTesting(.userTranscript("刷新页面。", isFinal: true), telemetryUtteranceID: "u_post_fail")
        await mockTransport.waitUntilPromoteEntered()
        frontBox.value = AppIdentity(name: "AppC", bundleID: "com.example.appc", pid: 999)
        await mockTransport.releasePromote()
        let fallback2Sent = await waitUntil { await mockTransport.formalSentTexts.count == 2 }
        XCTAssertTrue(fallback2Sent)
        let textsAfterFail = await mockTransport.formalSentTexts
        XCTAssertTrue(textsAfterFail[1].contains("AppC"), "Post-await .failed fallback after focus drift must target fresh AppC, not stale AppB onset")
        XCTAssertFalse(textsAfterFail[1].contains("AppB"))

        // Subcase C (P1-3 / P1-4 / P1-6): Real ResponsesClient two-phase transaction boundaries:
        // 1) Pre-completed abort BEFORE confirm rolls back window, server RID, and usageTotals atomically;
        // 2) After `confirmPromotedSpeculativeAdoption`, late abort & cancel NEVER roll back the adopted turn;
        // 3) Live stream that triggered 160->82 item watermark prune + chain reset rolls back cleanly to 159 items + resp_seed on abort!
        let recorder = TTFT4StreamRecorder()
        let realClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-post-await-real-rollback",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        // C1: Pre-completed -> abort BEFORE confirm -> rolls back cleanly to 0 items!
        let rawRealSpecID = await realClient.startSpeculativeResponse("precompleted", attachedJPEG: nil)
        let realSpecID = try XCTUnwrap(rawRealSpecID)
        let realStarted = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(realStarted)
        let rawRealHandle = await recorder.handle(at: 0)
        let realHandle = try XCTUnwrap(rawRealHandle)
        await realHandle.yieldSSE(sseCompletedPayload(responseID: "resp_precompleted", deltas: ["click\n"]))
        await realHandle.finish()
        try? await Task.sleep(nanoseconds: 50_000_000)

        let promoteResult = await realClient.promoteSpeculativeResponse(id: realSpecID)
        guard case .promoted(let snap) = promoteResult else {
            return XCTFail("Expected pre-completed speculative turn to promote")
        }
        XCTAssertTrue(snap.isCompleted)
        let windowAfterPromote = await realClient.conversationSnapshot().items.count
        XCTAssertEqual(windowAfterPromote, 2)

        await realClient.abortSpeculativePromotion(id: realSpecID, responseGeneration: snap.responseGeneration)
        let windowAfterRollback = await realClient.conversationSnapshot().items.count
        let ridAfterRollback = await realClient.currentServerResponseID()
        let usageAfterRollback = await realClient.currentUsageSummary().responseCount
        XCTAssertEqual(windowAfterRollback, 0, "Pre-confirm abort must roll back pre-completed promoted items")
        XCTAssertNil(ridAfterRollback, "Pre-confirm abort must restore pre-promote server response ID")
        XCTAssertEqual(usageAfterRollback, 0, "Pre-confirm abort must restore pre-promote usageTotals")

        // C2 (P1-3): Pre-completed -> CONFIRM adoption -> late abort/cancel MUST NEVER roll back formal history!
        let rawConfirmedID = await realClient.startSpeculativeResponse("adopted_turn", attachedJPEG: nil)
        let confirmedID = try XCTUnwrap(rawConfirmedID)
        let confStarted = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(confStarted)
        let rawConfHandle = await recorder.handle(at: 1)
        let confHandle = try XCTUnwrap(rawConfHandle)
        await confHandle.yieldSSE(sseCompletedPayload(responseID: "resp_adopted_ok", deltas: ["stop\n"]))
        await confHandle.finish()
        try? await Task.sleep(nanoseconds: 50_000_000)

        let confPromote = await realClient.promoteSpeculativeResponse(id: confirmedID)
        guard case .promoted(let confSnap) = confPromote, let confGen = confSnap.responseGeneration else {
            return XCTFail("Expected speculative turn to promote")
        }
        realClient.confirmPromotedSpeculativeAdoption(responseGeneration: confGen, turn: 1, round: 1, callID: "t001-r01")
        // Late abort & late cancel with the same ID/gen MUST be strict no-ops!
        await realClient.abortSpeculativePromotion(id: confirmedID, responseGeneration: confGen)
        await realClient.cancelPromotedSpeculativeResponse(id: confirmedID)
        let windowAfterConfirmedCancel = await realClient.conversationSnapshot().items.count
        let ridAfterConfirmedCancel = await realClient.currentServerResponseID()
        XCTAssertEqual(windowAfterConfirmedCancel, 2, "Late cancel/abort after confirm must NEVER roll back adopted formal history")
        XCTAssertEqual(ridAfterConfirmedCancel, "resp_adopted_ok", "Late cancel/abort after confirm must preserve server response chain")

        // C3 (P1-4 / P1-6): Live stream hitting 160->82 item watermark prune + chain reset -> abort BEFORE confirm
        // MUST restore ALL 159 pre-prune items AND restore `resp_seed_159`!
        await realClient.resetConversation(rotateCacheKey: false)
        for i in 0..<157 {
            try await realClient.sendUserText("hist_\(i)", attachedJPEG: nil, triggerResponse: false)
        }
        let seedTask = Task {
            try await realClient.sendUserText("hist_157", attachedJPEG: nil, triggerResponse: true)
        }
        let seedReq = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(seedReq)
        let rawSeedH = await recorder.handle(at: 2)
        let seedH = try XCTUnwrap(rawSeedH)
        await seedH.yieldSSE(sseCompletedPayload(responseID: "resp_seed_159", deltas: ["ok\n"]))
        await seedH.finish()
        try await seedTask.value
        let prePruneCount = await realClient.conversationSnapshot().items.count
        XCTAssertEqual(prePruneCount, 159)

        let rawLivePruneID = await realClient.startSpeculativeResponse("spec_160_live", attachedJPEG: nil)
        let livePruneID = try XCTUnwrap(rawLivePruneID)
        let livePruneReq = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(livePruneReq)
        let rawLiveH = await recorder.handle(at: 3)
        let liveH = try XCTUnwrap(rawLiveH)
        await liveH.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_160\"}}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        let livePromote = await realClient.promoteSpeculativeResponse(id: livePruneID)
        guard case .promoted(let liveSnap) = livePromote else {
            return XCTFail("Expected live speculative turn to promote")
        }
        XCTAssertFalse(liveSnap.isCompleted)
        // Mismatched ID must NEVER flip `.awaitingAdoption` to `.aborted`!
        await realClient.abortSpeculativePromotion(id: UUID(), responseGeneration: liveSnap.responseGeneration)
        let countAfterWrongIDAbort = await realClient.conversationSnapshot().items.count
        XCTAssertEqual(countAfterWrongIDAbort, 82, "Mismatched ID abort must not disturb awaiting promotion")

        // Legitimate pre-confirm abort still succeeds after mismatched-ID attempt and restores 159 items + resp_seed_159!
        await realClient.abortSpeculativePromotion(id: livePruneID, responseGeneration: liveSnap.responseGeneration)
        let liveTerminated = await liveH.waitForTermination()
        XCTAssertTrue(liveTerminated, "Pre-confirm abort must cancel live speculative stream")
        let restoredCount = await realClient.conversationSnapshot().items.count
        let restoredRID = await realClient.currentServerResponseID()
        XCTAssertEqual(restoredCount, 159, "Pre-confirm abort of live speculative turn must undo 160->82 watermark prune")
        XCTAssertEqual(restoredRID, "resp_seed_159", "Pre-confirm abort of live speculative turn must restore pre-prune previous_response_id")

        // C4 (Round-2 Item 1): Generic `cancelResponse()` while a promotion is still `.awaitingAdoption`
        // MUST atomically restore the full pre-promote 159-item window & server chain (never leave unconfirmed items behind)!
        let rawGenericCancelID = await realClient.startSpeculativeResponse("spec_160_generic_cancel", attachedJPEG: nil)
        let genericCancelID = try XCTUnwrap(rawGenericCancelID)
        let genericCancelReq = await waitUntil { await recorder.requestCount() == 5 }
        XCTAssertTrue(genericCancelReq)
        let rawGenericH = await recorder.handle(at: 4)
        let genericH = try XCTUnwrap(rawGenericH)
        await genericH.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_generic_cancel\"}}\n\n")
        try? await Task.sleep(nanoseconds: 30_000_000)

        let genericPromote = await realClient.promoteSpeculativeResponse(id: genericCancelID)
        guard case .promoted = genericPromote else {
            return XCTFail("Expected live speculative turn to promote")
        }
        let countBeforeGenericCancel = await realClient.conversationSnapshot().items.count
        XCTAssertEqual(countBeforeGenericCancel, 82)
        await realClient.cancelResponse()
        let genericTerminated = await genericH.waitForTermination()
        XCTAssertTrue(genericTerminated)
        let countAfterGenericCancel = await realClient.conversationSnapshot().items.count
        let ridAfterGenericCancel = await realClient.currentServerResponseID()
        XCTAssertEqual(countAfterGenericCancel, 159, "Generic cancelResponse() on .awaitingAdoption must restore full 159-item pre-promote history")
        XCTAssertEqual(ridAfterGenericCancel, "resp_seed_159", "Generic cancelResponse() on .awaitingAdoption must restore pre-promote previous_response_id")
    }

    @MainActor
    func testTTFT41P19SpeechOnsetPrewarmInAppANeverReusedAfterSwitchingToAppBBeforeSpeechStopped() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let cfg = makeTestEnvConfig()
        let recorder = TTFT4StreamRecorder()

        func makeTaggedFrame(tagByte: UInt8) throws -> CapturedFrame {
            let base = try makeSolidFrame(displayID: 401)
            return CapturedFrame(
                cgImage: base.cgImage,
                jpegData: Data([0xFF, 0xD8, tagByte, tagByte, tagByte, 0xFF, 0xD9]),
                geometry: base.geometry,
                thumbnail: base.thumbnail,
                capturedAt: CFAbsoluteTimeGetCurrent()
            )
        }
        let frameA = try makeTaggedFrame(tagByte: 0xAA)
        let frameB = try makeTaggedFrame(tagByte: 0xBB)
        let frameC = try makeTaggedFrame(tagByte: 0xCC)
        let frameAEncoded = frameA.jpegData.base64EncodedString()
        let frameBEncoded = frameB.jpegData.base64EncodedString()
        let frameCEncoded = frameC.jpegData.base64EncodedString()

        let activeFrameBox = TTFT4LockedBox(frameA)
        let frontBox = TTFT4LockedBox(AppIdentity(name: "AppA", bundleID: "com.example.appa", pid: 1001))
        let windowIDBox = TTFT4LockedBox<CGWindowID?>(101)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-p19-focus-drift",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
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
                captureFrame: { _ in activeFrameBox.value },
                frontmostAppProvider: { frontBox.value },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in windowIDBox.value }
        await session.wireRealtimeEventsForTesting()

        state.isVoiceActive = true
        state.phase = .listening

        // 1. Speech starts while focused on AppA (pid=1001, window=101) -> prewarms Frame A.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_1")
        let prewarmedA = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameA.jpegData }
        XCTAssertTrue(prewarmedA)

        // 2. User switches to AppB (pid=2002, window=202) mid-utterance BEFORE `.speechStopped`!
        frontBox.value = AppIdentity(name: "AppB", bundleID: "com.example.appb", pid: 2002)
        windowIDBox.value = 202
        activeFrameBox.value = frameB

        session.dispatchEventForTesting(.userTranscript("点一下中间", isFinal: false), telemetryUtteranceID: "u_p19_1")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_1")

        let spec1Launched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(spec1Launched)
        let bodies1 = try await recorder.decodedBodies()
        let wire1 = String(decoding: try JSONSerialization.data(withJSONObject: bodies1[0], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(wire1.contains("AppB"), "Speculative request must target current AppB, not drifted onset AppA")
        XCTAssertFalse(wire1.contains("AppA"), "Speculative request must NEVER retain drifted onset AppA identity")
        XCTAssertTrue(wire1.contains(frameBEncoded), "Speculative request must capture fresh Frame B")
        XCTAssertFalse(wire1.contains(frameAEncoded), "Speculative request must NEVER reuse stale AppA prewarmed Frame A")

        let rawSpec1 = await recorder.handle(at: 0)
        let spec1 = try XCTUnwrap(rawSpec1)
        await spec1.yieldSSE(sseCompletedPayload(responseID: "resp_p19_b", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await spec1.finish()

        session.dispatchEventForTesting(.userTranscript("点一下中间。", isFinal: true), telemetryUtteranceID: "u_p19_1")
        let promoted1 = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_p19_b" && state.phase == .listening && !session.isCommandRunnerActive
        }
        XCTAssertTrue(promoted1)
        XCTAssertEqual(session.turnDefaultTargetApp?.pid, 2002, "Adopted turn must target AppB")

        // 3. Same-app window switch (pid=2002, window=202 -> 303) before `.speechStopped` + Final mismatch fallback:
        // NEITHER speculation NOR mismatch fallback may reuse window 202's stale Frame B!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_2")
        let prewarmedB = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameB.jpegData }
        XCTAssertTrue(prewarmedB)

        windowIDBox.value = 303
        activeFrameBox.value = frameC
        session.dispatchEventForTesting(.userTranscript("打开菜单", isFinal: false), telemetryUtteranceID: "u_p19_2")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_2")
        let spec2Launched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(spec2Launched)
        session.dispatchEventForTesting(.userTranscript("关闭窗口", isFinal: true), telemetryUtteranceID: "u_p19_2")
        let fb2Launched = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(fb2Launched)
        let rawFb2 = await recorder.handle(at: 2)
        let fb2 = try XCTUnwrap(rawFb2)
        await fb2.yieldSSE(sseCompletedPayload(responseID: "resp_p19_c", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fb2.finish()
        let done2 = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(done2)

        let bodiesAll = try await recorder.decodedBodies()
        let spec2Wire = String(decoding: try JSONSerialization.data(withJSONObject: bodiesAll[1], options: [.withoutEscapingSlashes]), as: UTF8.self)
        let fb2Wire = String(decoding: try JSONSerialization.data(withJSONObject: bodiesAll[2], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(spec2Wire.contains(frameCEncoded), "Same-app window switch must force fresh Frame C for speculation")
        XCTAssertFalse(spec2Wire.contains(frameBEncoded), "Same-app window switch must NEVER reuse window 202 Frame B")
        XCTAssertTrue(fb2Wire.contains(frameCEncoded), "Fallback after window-drifted onset must use fresh Frame C")
        XCTAssertFalse(fb2Wire.contains(frameBEncoded), "Fallback must NEVER reuse window 202 stale prewarmed Frame B")

        // 4. Round-2 Item 2: Unknown `windowID == nil` fail-closes prewarm reuse, AND skipped speculation
        //    under focus drift invalidates stale `speechOnsetSnapshot` so formal fallback captures fresh AppA frame!
        windowIDBox.value = nil
        activeFrameBox.value = frameA
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_nil_win")
        let prewarmedNilWin = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameA.jpegData }
        XCTAssertTrue(prewarmedNilWin)
        activeFrameBox.value = frameB
        session.dispatchEventForTesting(.userTranscript("确认一下", isFinal: false), telemetryUtteranceID: "u_p19_nil_win")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_nil_win")
        let specNilWinLaunched = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(specNilWinLaunched)
        let nilWinBodies = try await recorder.decodedBodies()
        let nilWinWire = String(decoding: try JSONSerialization.data(withJSONObject: nilWinBodies[3], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(nilWinWire.contains(frameBEncoded), "Unknown windowID == nil must fail closed and capture fresh Frame B instead of reusing Frame A")
        XCTAssertFalse(nilWinWire.contains(frameAEncoded))
        session.interrupt(playCue: false)
        session.dispatchEventForTesting(.userTranscript("确认一下", isFinal: true), telemetryUtteranceID: "u_p19_nil_win")

        // Skipped speculation (display_transition) with focus drift AppB -> AppA must STILL invalidate stale AppB onset!
        windowIDBox.value = 202
        frontBox.value = AppIdentity(name: "AppB", bundleID: "com.example.appb", pid: 2002)
        activeFrameBox.value = frameB
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_skip_drift")
        let prewarmedForSkip = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameB.jpegData }
        XCTAssertTrue(prewarmedForSkip)
        _ = session.multiDisplayCoordinator.routeMove(
            compositePoint: .zero,
            target: .mainView(displayID: 502, localPicturePoint: .zero),
            hasHeldInputs: false
        )
        frontBox.value = AppIdentity(name: "AppA", bundleID: "com.example.appa", pid: 1001)
        windowIDBox.value = 101
        activeFrameBox.value = frameA
        session.dispatchEventForTesting(.userTranscript("点确定", isFinal: false), telemetryUtteranceID: "u_p19_skip_drift")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_skip_drift")
        XCTAssertNil(session.speechOnsetSnapshot, "Skipped speculation under focus drift must invalidate stale AppB speechOnsetSnapshot")
        _ = session.multiDisplayCoordinator.acceptFrame(displayID: 502)
        session.dispatchEventForTesting(.userTranscript("点确定。", isFinal: true), telemetryUtteranceID: "u_p19_skip_drift")
        let fbSkipStarted = await waitUntil { await recorder.requestCount() == 5 }
        XCTAssertTrue(fbSkipStarted)
        let rawFbSkip = await recorder.handle(at: 4)
        let fbSkip = try XCTUnwrap(rawFbSkip)
        await fbSkip.yieldSSE(sseCompletedPayload(responseID: "resp_p19_skip_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fbSkip.finish()
        let skipFbBodies = try await recorder.decodedBodies()
        let skipFbWire = String(decoding: try JSONSerialization.data(withJSONObject: skipFbBodies[4], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(skipFbWire.contains("AppA") && skipFbWire.contains(frameAEncoded), "Formal fallback after skipped drifted speculation must use fresh AppA Frame A")
        XCTAssertFalse(skipFbWire.contains("AppB") || skipFbWire.contains(frameBEncoded))
    }

    @MainActor
    func testTTFT41DispatchedBeforeUUIDReturnCancellationStillCountsStrikeAndLogsDispatchedTrue() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let frame = try makeSolidFrame(displayID: 401)
        let mockTransport = TTFT4SuspendedStartMockTransport()

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: mockTransport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        state.isVoiceActive = true
        state.phase = .listening

        // Launch speculative turn: transport marks `attempt.tryMarkDispatched()` BEFORE returning handle UUID!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_race")
        session.dispatchEventForTesting(.userTranscript("旧文本", isFinal: false), telemetryUtteranceID: "u_race")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_race")
        await mockTransport.waitUntilDispatched()

        // While PendingSpeculativeTurn.launchState is STILL `.launching` (UUID not returned yet!),
        // deliver mismatched Final -> shared atomic SpeculativeAttemptState MUST report dispatched == true
        // and increment speculativeMismatchStreak from 0 to 1!
        session.dispatchEventForTesting(.userTranscript("新文本", isFinal: true), telemetryUtteranceID: "u_race")
        XCTAssertEqual(session.speculativeMismatchStreak, 1, "Cross-actor dispatched request cancelled during .launching MUST still count strike")

        // Release suspended start -> late UUID MUST be discarded cleanly!
        await mockTransport.releaseStart()
        let lateDiscarded = await waitUntil {
            guard let id = await mockTransport.returnedID else { return false }
            let discarded = await mockTransport.discardedSpeculativeIDs
            return discarded == [id]
        }
        XCTAssertTrue(lateDiscarded, "Late UUID returned after pre-return cancellation must be discarded immediately")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let outcome = try XCTUnwrap(records.first { ($0["name"] as? String) == "speculative.outcome" })
        XCTAssertEqual(outcome["hit"] as? Bool, false)
        XCTAssertEqual(outcome["reason"] as? String, "text_mismatch")
        XCTAssertEqual(outcome["request_dispatched"] as? Bool, true)
        XCTAssertEqual(outcome["utterance_id"] as? String, "u_race")
    }

    @MainActor
    func testTTFT41SameSourceStoppedPartialEarlyDuplicateDedupAndLegacySkipTelemetry() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL)
        let recorder = TTFT4StreamRecorder()
        let frame = try makeSolidFrame(displayID: 401)
        let clock = TTFT4FakeClock(start: 6000.0)
        let gate = ResponsesRateLimitGate(clock: { clock.now })

        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "ttft41-p17-p18",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TTFT4ControlledStreamHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            },
            rateLimitGate: gate
        )
        let transport = ResponsesVoiceDirectTransport(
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
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 401) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 401 }
        session.frontmostWindowIDProviderForTesting = { _ in 101 }
        await session.wireRealtimeEventsForTesting()
        try await transport.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s_p17"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s_p17","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        state.isVoiceActive = true
        state.phase = .listening

        // 1. P1-7: Retracted partial (`intermediate: ""`) -> ASR commit snapshot is empty, so speechStopped
        //    MUST NOT launch speculation even if HUD still held an intermediate hypothesis!
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_ret","intermediate":"噪声"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_ret","intermediate":""}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped","item_id":"item_ret"}"#)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterRetracted = await recorder.requestCount()
        XCTAssertEqual(countAfterRetracted, 0, "Empty authoritative commit snapshot must prevent speculation")
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_ret"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_ret","transcript":""}"#)
        let recovered = await waitUntil { state.phase == .listening && !session.isSpeechStoppedWatchdogArmedForTesting }
        XCTAssertTrue(recovered)

        // 2. P1-8: Duplicate `.speechStopped` arriving AFTER `u_done` already finished MUST be dropped early
        //    (must NOT arm watchdog or swallow the next utterance `u_next`!)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_done")
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false), telemetryUtteranceID: "u_done")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_done")
        session.dispatchEventForTesting(.userTranscript("", isFinal: true), telemetryUtteranceID: "u_done")
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting)

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_done")
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting, "Late duplicate speechStopped for finished u_done must NOT re-arm watchdog")

        // Round-2 Item 3: Late duplicate `.speechStopped` for `u_done` arriving while `u_next` is actively speaking
        // MUST be dropped BEFORE mutating `voiceUtteranceActive`, keeping `u_next` partial & final intact!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_next")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: false), telemetryUtteranceID: "u_next")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_done")
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial, "Late duplicate speechStopped for u_done must not disrupt active u_next listening state")
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting)

        // Round-2 Item 3: Utterance-bound `lastSpeechStoppedPartialTranscript(forUtteranceID:)` returns nil on mismatched ID.
        XCTAssertNil(transport.lastSpeechStoppedPartialTranscript(forUtteranceID: "u_unknown_mismatch"))

        // 3. P1-8: Legacy `startSpeculativeResponse(_:attachedJPEG:)` rate-limit skip emits `trigger_source` + `request_dispatched: false`.
        gate.arm(retryAfter: 35)
        let skippedLegacy = await responsesClient.startSpeculativeResponse("legacy_rate_limited", attachedJPEG: nil)
        XCTAssertNil(skippedLegacy)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let legacySkip = try XCTUnwrap(records.first {
            ($0["name"] as? String) == "speculative.skipped" && ($0["reason"] as? String) == "rate_limit_cooldown"
        })
        XCTAssertEqual(legacySkip["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(legacySkip["request_dispatched"] as? Bool, false)
    }
}
