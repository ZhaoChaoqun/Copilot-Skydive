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
        final class VisualRollbackRunRouter: LocalDecisionPredicting, @unchecked Sendable {
            func warmUp() async {}
            func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { .abstain("unused") }
            func route(_ input: VoiceRouterInput) async -> VoiceRouterVerdict {
                VoiceRouterVerdict(decision: .run, probabilities: [.run: 0.95], latencyMs: 1.0)
            }
        }
        let session = DesktopSession(
            state: state, config: cfg, realtime: client, telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Test", bundleID: "com.example.test", pid: 401) }
            ),
            voiceRouter: VisualRollbackRunRouter()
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

        // Physical interrupt rolls back the uncommitted request while preserving the already-applied
        // visual edit summary across subsequent turns.
        session.interrupt(playCue: false)
        guard await waitUntil(condition: { await client.conversationSnapshot().items.isEmpty }) else {
            return XCTFail("Expected the first input to roll back after interrupt")
        }
        if promoteMiddleRequest {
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
        // Interrupt the uncommitted middle turn physically, then submit a third voice turn ->
        // the preserved visual edit summary must still appear cleanly on request #3!
        session.interrupt(playCue: false)
        guard await waitUntil(condition: { await client.conversationSnapshot().items.isEmpty }) else {
            return XCTFail("Expected the second uncommitted input to roll back after interrupt")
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








    // MARK: - 2. Speculative MISS (Text Mismatch -> Cancel Stream, Zero Side Effects, Fallback Submit)


    // MARK: - 3. Speculative MISS (Frontmost Switch, Display Switch, Interrupt, HTTP Failure)


    // MARK: - 4. Kill Switch & Trigger Safety Guards


    // MARK: - 5. End-to-End 160ms Stable Partial -> ResponsesVoiceDirectTransport -> Speculative HIT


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
        let preEmptyCount = await recorder.requestCount()
        XCTAssertEqual(preEmptyCount, 0, "Single-track wait partial must not waste a speculative LLM request")

        // 2. Voice Live returns whitespace-only `.completed` -> MUST recover HUD back to `.listening`
        // and NEVER call submitPrompt!
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_blank"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_blank","transcript":"   \n  "}"#)

        let recovered = await waitUntil {
            state.phase == .listening
                && state.statusText == "正在聆听…"
                && state.transcriptFeedback.phase == .hidden
        }
        XCTAssertTrue(recovered, "Empty/whitespace .completed must recover HUD cleanly back to .listening")
        let reqCount = await recorder.requestCount()
        XCTAssertEqual(reqCount, 0, "Empty .completed must NEVER invoke submitPrompt()")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        XCTAssertTrue(
            records.contains { ($0["name"] as? String) == "transcription.empty_completed" },
            "Empty ASR completion must emit transcription.empty_completed"
        )
        XCTAssertFalse(
            records.contains { ($0["name"] as? String) == "speculative.outcome" },
            "Single-track architecture must not emit legacy speculative.outcome events"
        )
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
        session.dispatchEventForTesting(.userTranscript("点一下中间。", isFinal: true), telemetryUtteranceID: "u_p19_1")

        let req1Launched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(req1Launched)
        let bodies1 = try await recorder.decodedBodies()
        let wire1 = String(decoding: try JSONSerialization.data(withJSONObject: bodies1[0], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(wire1.contains(frameBEncoded), "Post-drift voice turn must capture fresh Frame B")
        XCTAssertFalse(wire1.contains(frameAEncoded), "Post-drift voice turn must NEVER reuse stale AppA prewarmed Frame A")

        let rawSpec1 = await recorder.handle(at: 0)
        let spec1 = try XCTUnwrap(rawSpec1)
        await spec1.yieldSSE(sseCompletedPayload(responseID: "resp_p19_b", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await spec1.finish()

        let promoted1 = await waitUntil {
            let rid = await responsesClient.currentServerResponseID()
            return rid == "resp_p19_b" && state.phase == .listening && !session.isCommandRunnerActive
        }
        XCTAssertTrue(promoted1)
        XCTAssertEqual(session.turnDefaultTargetApp?.pid, 2002, "Adopted turn must target AppB")

        // 3. Same-app window switch (pid=2002, window=202 -> 303) before Final:
        // must NEVER reuse window 202's stale Frame B!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_2")
        let prewarmedB = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameB.jpegData }
        XCTAssertTrue(prewarmedB)

        windowIDBox.value = 303
        activeFrameBox.value = frameC
        session.dispatchEventForTesting(.userTranscript("打开菜单", isFinal: false), telemetryUtteranceID: "u_p19_2")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_2")
        session.dispatchEventForTesting(.userTranscript("关闭窗口", isFinal: true), telemetryUtteranceID: "u_p19_2")
        let req2Launched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(req2Launched)
        let rawFb2 = await recorder.handle(at: 1)
        let fb2 = try XCTUnwrap(rawFb2)
        await fb2.yieldSSE(sseCompletedPayload(responseID: "resp_p19_c", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fb2.finish()
        let done2 = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(done2)

        let bodiesAll = try await recorder.decodedBodies()
        let fb2Wire = String(decoding: try JSONSerialization.data(withJSONObject: bodiesAll[1], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(fb2Wire.contains(frameCEncoded), "Same-app window switch must force fresh Frame C")
        XCTAssertFalse(fb2Wire.contains(frameBEncoded), "Same-app window switch must NEVER reuse window 202 stale prewarmed Frame B")

        // 4. Unknown `windowID == nil` fail-closes prewarm reuse, AND focus drift AppB -> AppA
        //    forces fresh AppA frame without reusing stale AppB onset!
        windowIDBox.value = nil
        activeFrameBox.value = frameA
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p19_nil_win")
        let prewarmedNilWin = await waitUntil { session.speechOnsetSnapshot?.prewarmedFrame?.jpegData == frameA.jpegData }
        XCTAssertTrue(prewarmedNilWin)
        activeFrameBox.value = frameB
        session.dispatchEventForTesting(.userTranscript("确认一下", isFinal: false), telemetryUtteranceID: "u_p19_nil_win")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p19_nil_win")
        session.dispatchEventForTesting(.userTranscript("确认一下", isFinal: true), telemetryUtteranceID: "u_p19_nil_win")
        let nilWinLaunched = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(nilWinLaunched)
        let nilWinBodies = try await recorder.decodedBodies()
        let nilWinWire = String(decoding: try JSONSerialization.data(withJSONObject: nilWinBodies[2], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(nilWinWire.contains(frameBEncoded), "Unknown windowID == nil must fail closed and capture fresh Frame B instead of reusing Frame A")
        XCTAssertFalse(nilWinWire.contains(frameAEncoded))
        let rawNil = await recorder.handle(at: 2)
        let hNil = try XCTUnwrap(rawNil)
        await hNil.yieldSSE(sseCompletedPayload(responseID: "resp_p19_nil", deltas: ["stop\n"]))
        await hNil.finish()
        let nilDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(nilDone)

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
        _ = session.multiDisplayCoordinator.acceptFrame(displayID: 502)
        session.dispatchEventForTesting(.userTranscript("点确定。", isFinal: true), telemetryUtteranceID: "u_p19_skip_drift")
        let fbSkipStarted = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(fbSkipStarted)
        let rawFbSkip = await recorder.handle(at: 3)
        let fbSkip = try XCTUnwrap(rawFbSkip)
        await fbSkip.yieldSSE(sseCompletedPayload(responseID: "resp_p19_skip_fb", deltas: ["ink text1 white 24 400,200:ok\n"]))
        await fbSkip.finish()
        let skipFbBodies = try await recorder.decodedBodies()
        let skipFbWire = String(decoding: try JSONSerialization.data(withJSONObject: skipFbBodies[3], options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(skipFbWire.contains("AppA") && skipFbWire.contains(frameAEncoded), "Formal fallback after skipped drifted speculation must use fresh AppA Frame A")
        XCTAssertFalse(skipFbWire.contains("AppB") || skipFbWire.contains(frameBEncoded))
    }


}
