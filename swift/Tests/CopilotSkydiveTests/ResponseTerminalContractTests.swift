import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private final class TerminalContractLockedBox<Value>: @unchecked Sendable {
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

private actor TerminalContractStreamHandle {
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var bufferedChunks: [Data] = []
    private var finished = false
    private var finishError: Error?

    func attach(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
        for chunk in bufferedChunks {
            continuation.yield(chunk)
        }
        bufferedChunks.removeAll()
        if finished {
            if let finishError {
                continuation.finish(throwing: finishError)
            } else {
                continuation.finish()
            }
        }
    }

    func yieldSSE(_ text: String) {
        let data = Data(text.utf8)
        if let continuation {
            continuation.yield(data)
        } else {
            bufferedChunks.append(data)
        }
    }

    func finish() {
        finished = true
        continuation?.finish()
    }

    func finish(throwing error: Error) {
        finished = true
        finishError = error
        continuation?.finish(throwing: error)
    }
}

private struct TerminalContractFakeLocalDecision: LocalDecisionPredicting {
    let score: @Sendable (CloudDecisionSnapshot) async -> LocalDecision

    func warmUp() async {}
    func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { await score(snapshot) }
}

private actor TerminalContractPromoteHookProxy: RealtimeTransport {
    private let inner: ResponsesClient
    private let duringPromote: @Sendable () -> Void

    init(inner: ResponsesClient, duringPromote: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.duringPromote = duringPromote
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async { await inner.setEventHandler(handler) }
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async { await inner.setVersionedEventHandler(handler) }
    func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async { await inner.setContextualEventHandler(handler) }
    nonisolated func reserveResponseGeneration() -> UInt64? { inner.reserveResponseGeneration() }
    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func connected() async -> Bool { await inner.connected() }
    func appendAudioPCM16(_ pcmData: Data) async { await inner.appendAudioPCM16(pcmData) }
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        try await inner.sendUserText(text, attachedJPEG: attachedJPEG, triggerResponse: triggerResponse)
    }
    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool, responseGeneration: UInt64?) async throws {
        try await inner.sendUserText(text, attachedImages: attachedImages, triggerResponse: triggerResponse, responseGeneration: responseGeneration)
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws { try await inner.sendScreenAttachment(jpeg, caption: caption) }
    func createResponse() async throws { try await inner.createResponse() }
    func cancelResponse() async { await inner.cancelResponse() }
    nonisolated var supportsSpeculativeResponses: Bool { inner.supportsSpeculativeResponses }
    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment], utteranceID: String?, attempt: SpeculativeAttemptState?) async -> UUID? {
        await inner.startSpeculativeResponse(text, attachedImages: attachedImages, utteranceID: utteranceID, attempt: attempt)
    }
    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        duringPromote()
        return await inner.promoteSpeculativeResponse(id: id)
    }
    func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async { await inner.abortSpeculativePromotion(id: id, responseGeneration: responseGeneration) }
    func discardSpeculativeResponse(id: UUID) async { await inner.discardSpeculativeResponse(id: id) }
    func cancelPromotedSpeculativeResponse(id: UUID) async { await inner.cancelPromotedSpeculativeResponse(id: id) }
}

private actor TerminalContractRecorder {
    private var requests: [URLRequest] = []
    private var handles: [TerminalContractStreamHandle] = []

    func record(request: URLRequest, handle: TerminalContractStreamHandle) {
        requests.append(request)
        handles.append(handle)
    }

    func count() -> Int { requests.count }

    func handle(at index: Int) -> TerminalContractStreamHandle? {
        guard index >= 0 && index < handles.count else { return nil }
        return handles[index]
    }

    func requestBodyString(at index: Int) -> String? {
        guard index >= 0 && index < requests.count, let body = requests[index].httpBody else { return nil }
        return String(data: body, encoding: .utf8)
    }

    func decodedRequestBody(at index: Int) -> [String: Any]? {
        guard index >= 0 && index < requests.count, let body = requests[index].httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: body, options: [])) as? [String: Any]
    }
}

final class ResponseTerminalContractTests: XCTestCase {
    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suite = "skydive.terminal.contract.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suite) })
    }

    private func makeSolidFrame() throws -> CapturedFrame {
        let w = 640
        let h = 360
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: info
        ))
        ctx.setFillColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: 1, originX: 0, originY: 0,
            screenWidth: 1280, screenHeight: 720,
            imageWidth: w, imageHeight: h,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 40, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeTestEnvConfig() -> EnvConfig {
        EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_RESPONSES_MODEL": "gpt-4.1",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "0",
            "SKYDIVE_CLOUD_DECISION_MODE": "off",
        ])
    }

    private func makeTelemetryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-terminal-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Usage presence distinction (missing vs {} vs malformed vs explicit 0/0)

    func testUsagePresenceCleanlyDistinguishesMissingEmptyMalformedAndExplicitZero() throws {
        let missing = ResponsesSSEParser.parseUsageInfo(from: [
            "type": "response.incomplete",
            "response": ["id": "r1", "status": "incomplete"]
        ])
        XCTAssertFalse(missing.usagePresent)
        XCTAssertFalse(missing.inputTokensPresent)
        XCTAssertFalse(missing.outputTokensPresent)
        XCTAssertNil(missing.inputTokens)
        XCTAssertNil(missing.outputTokens)
        XCTAssertNil(missing.usage)

        let emptyObj = ResponsesSSEParser.parseUsageInfo(from: [
            "type": "response.incomplete",
            "response": ["id": "r2", "status": "incomplete", "usage": [:]]
        ])
        XCTAssertTrue(emptyObj.usagePresent)
        XCTAssertFalse(emptyObj.inputTokensPresent)
        XCTAssertFalse(emptyObj.outputTokensPresent)
        XCTAssertNil(emptyObj.inputTokens)
        XCTAssertNil(emptyObj.outputTokens)
        XCTAssertNil(emptyObj.usage)

        let malformed = ResponsesSSEParser.parseUsageInfo(from: [
            "type": "response.incomplete",
            "response": ["id": "r3", "usage": ["input_tokens": true, "output_tokens": "bad"]]
        ])
        XCTAssertTrue(malformed.usagePresent)
        XCTAssertFalse(malformed.inputTokensPresent)
        XCTAssertFalse(malformed.outputTokensPresent)
        XCTAssertNil(malformed.usage)

        let explicitZero = ResponsesSSEParser.parseUsageInfo(from: [
            "type": "response.incomplete",
            "response": ["id": "r4", "usage": ["input_tokens": 0, "output_tokens": 0]]
        ])
        XCTAssertTrue(explicitZero.usagePresent)
        XCTAssertTrue(explicitZero.inputTokensPresent)
        XCTAssertTrue(explicitZero.outputTokensPresent)
        XCTAssertEqual(explicitZero.inputTokens, 0)
        XCTAssertEqual(explicitZero.outputTokens, 0)
        XCTAssertEqual(explicitZero.usage, ResponsesUsage(inputTokens: 0, outputTokens: 0))

        // JSONSerialization regression guard: bridged __NSCFNumber(0/1) MUST parse as Int while __NSCFBoolean(true/false) MUST be rejected!
        let jsonZeroObj = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(#"{"type":"response.incomplete","response":{"id":"r5","usage":{"input_tokens":0,"output_tokens":1}}}"#.utf8)
            ) as? [String: Any]
        )
        let jsonZero = ResponsesSSEParser.parseUsageInfo(from: jsonZeroObj)
        XCTAssertTrue(jsonZero.usagePresent)
        XCTAssertTrue(jsonZero.inputTokensPresent)
        XCTAssertTrue(jsonZero.outputTokensPresent)
        XCTAssertEqual(jsonZero.inputTokens, 0)
        XCTAssertEqual(jsonZero.outputTokens, 1)

        let jsonBoolObj = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(#"{"type":"response.incomplete","response":{"id":"r6","usage":{"input_tokens":false,"output_tokens":true}}}"#.utf8)
            ) as? [String: Any]
        )
        let jsonBool = ResponsesSSEParser.parseUsageInfo(from: jsonBoolObj)
        XCTAssertTrue(jsonBool.usagePresent)
        XCTAssertFalse(jsonBool.inputTokensPresent)
        XCTAssertFalse(jsonBool.outputTokensPresent)
        XCTAssertNil(jsonBool.usage)
    }

    func testHTTPRequestIDHeaderExtractionIsCaseInsensitiveAndPrioritized() throws {
        let url = try XCTUnwrap(URL(string: "https://example.openai.azure.com/openai/v1/responses"))
        let apimResp = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["APIM-Request-Id": "apim-123", "x-request-id": "xreq-456"]
        )
        XCTAssertEqual(ResponsesHTTPStreamResponse.extractRequestID(from: apimResp), "apim-123")

        let xReqResp = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["X-Request-ID": "xreq-456", "x-ms-request-id": "xms-789"]
        )
        XCTAssertEqual(ResponsesHTTPStreamResponse.extractRequestID(from: xReqResp), "xreq-456")

        let xMsResp = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["X-MS-Request-Id": "xms-789"]
        )
        XCTAssertEqual(ResponsesHTTPStreamResponse.extractRequestID(from: xMsResp), "xms-789")
    }

    // MARK: - 2. Content-filter 49-char single delta + 0/0 usage -> .filtered, no history poison, no ttf_meaningful

    @MainActor
    func testContentFilterRefusalIsTypedFilteredNeverCompletedNeverPersistedAndNeverLogsTTFMeaningful() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-content-filter",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(
                    statusCode: 200,
                    chunks: stream,
                    requestID: "apim-req-174-filter"
                )
            }
        )

        let completionResult = TerminalContractLockedBox<(reply: String, error: String?)?>(nil)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 101) },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { reply, error in
            completionResult.value = (reply, error)
        }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let refusal = "I'm sorry, but I cannot assist with that request."
        XCTAssertEqual(refusal.count, 49)

        session.submitTextPrompt("请帮我继续操作")
        let req1Started = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(req1Started)

        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_filter_1\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(refusal)\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_filter_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"content_filters\":[{\"blocked\":true,\"source_type\":\"prompt\",\"text\":\"RAW_SENSITIVE_SNIPPET_MUST_NOT_LOG\",\"content_filter_results\":{\"jailbreak\":{\"filtered\":true,\"detected\":true},\"hate\":{\"filtered\":false}}}],\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(refusal)\"}]}],\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n" +
            "data: [DONE]\n\n"
        )
        await h1.finish()

        let finished1 = await waitUntil { completionResult.value != nil && state.phase == .idle }
        XCTAssertTrue(finished1)

        // 1. Typed outcome & localized notice (never raw English refusal).
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .filtered(reason: "content_filter"))
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)
        XCTAssertFalse(state.streamingAnswer.contains(refusal))
        XCTAssertNotNil(completionResult.value?.error)
        XCTAssertTrue(completionResult.value?.error?.contains("filtered") == true)
        XCTAssertTrue(state.notes.isEmpty, "Filtered refusal must NOT be saved to session notes")

        // 2. Refusal prose MUST NOT be committed in conversationWindow or re-sent on next turn!
        let snapshot = await client.conversationSnapshot()
        for item in snapshot.items {
            if case .message(let role, let parts) = item {
                XCTAssertNotEqual(role, .assistant, "Filtered refusal assistant item must be rolled back from conversationWindow")
                for part in parts {
                    if case .outputText(let txt) = part {
                        XCTAssertFalse(txt.contains(refusal))
                    }
                }
            }
        }

        // Send Turn 2 and confirm Turn 2 wire body contains ZERO refusal text.
        completionResult.value = nil
        session.submitTextPrompt("下一条正常指令")
        let req2Started = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(req2Started)
        let rawBody2 = await recorder.requestBodyString(at: 1)
        let body2 = try XCTUnwrap(rawBody2)
        XCTAssertFalse(body2.contains(refusal), "Next turn after resetServerChain must NEVER replay rolled-back refusal prose")
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_ok_2\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ok_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":500,\"output_tokens\":4}}}\n\n"
        )
        await h2.finish()
        _ = await waitUntil { completionResult.value != nil && state.phase == .idle }

        // 3. Telemetry checks: response.terminal captured all 7 diagnostic fields, turn.end != completed, ZERO ttf_meaningful, zero raw filter snippets!
        telemetry.flush()
        let rawLog = try String(contentsOf: telemetryURL, encoding: .utf8)
        XCTAssertFalse(rawLog.contains("RAW_SENSITIVE_SNIPPET_MUST_NOT_LOG"), "content_filters must never log raw filtered text snippets")

        let records = try readTelemetryRecords(at: telemetryURL)
        let turn1Ends = records.filter { ($0["name"] as? String) == "turn.end" && ($0["turn"] as? Int) == 1 }
        XCTAssertEqual(turn1Ends.count, 1)
        XCTAssertEqual(turn1Ends[0]["status"] as? String, "filtered")
        XCTAssertNotEqual(turn1Ends[0]["status"] as? String, "completed")

        let turn1Meaningful = records.filter { ($0["name"] as? String) == "turn.ttf_meaningful" && ($0["turn"] as? Int) == 1 }
        XCTAssertTrue(turn1Meaningful.isEmpty, "Content-filter refusal must NOT emit turn.ttf_meaningful")

        let turn1Terminal = try XCTUnwrap(records.first { ($0["name"] as? String) == "response.terminal" && ($0["turn"] as? Int) == 1 })
        XCTAssertEqual(turn1Terminal["outcome"] as? String, "filtered")
        XCTAssertEqual(turn1Terminal["incomplete_reason"] as? String, "content_filter")
        XCTAssertEqual(turn1Terminal["response_status"] as? String, "incomplete")
        XCTAssertEqual(turn1Terminal["http_status_code"] as? Int, 200)
        XCTAssertEqual(turn1Terminal["request_id"] as? String, "apim-req-174-filter")
        XCTAssertEqual(turn1Terminal["usage_present"] as? Bool, true)
        XCTAssertEqual(turn1Terminal["input_tokens_present"] as? Bool, true)
        XCTAssertEqual(turn1Terminal["output_tokens_present"] as? Bool, true)
        XCTAssertEqual(turn1Terminal["input_tokens"] as? Int, 0)
        XCTAssertEqual(turn1Terminal["output_tokens"] as? Int, 0)
        XCTAssertEqual(turn1Terminal["first_delta_chars"] as? Int, 49)
        XCTAssertEqual(turn1Terminal["delta_count"] as? Int, 1)
        XCTAssertEqual(turn1Terminal["used_previous_response_id"] as? Bool, false)
        XCTAssertEqual(turn1Terminal["transmitted_image_count"] as? Int, 1)
        XCTAssertEqual(turn1Terminal["retained_image_count"] as? Int, 1)
        XCTAssertEqual(turn1Terminal["output_content_types"] as? [String], ["output_text"])
        let filters = try XCTUnwrap(turn1Terminal["content_filters"] as? [[String: Any]])
        XCTAssertEqual(filters.first?["blocked"] as? Bool, true)
        XCTAssertEqual(filters.first?["source_type"] as? String, "prompt")
        XCTAssertEqual(filters.first?["filtered_categories"] as? [String], ["jailbreak"])
    }

    // MARK: - 3. Missing incomplete_details + 0/0 usage + 0 commands -> .incompleteUnknown, NOT completed

    @MainActor
    func testMissingIncompleteDetailsZeroUsageZeroCommandsFinalizesAsIncompleteUnknownNotCompleted() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-incomplete-unknown",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream, requestID: "xreq-unknown-1")
            }
        )

        let completionError = TerminalContractLockedBox<String?>(nil)
        let completedFlag = TerminalContractLockedBox(false)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 102) },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { _, err in
            completionError.value = err
            completedFlag.value = true
        }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let refusal = "I'm sorry, but I cannot assist with that request."
        session.submitTextPrompt("测试未知 incomplete")
        let incStarted = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(incStarted)

        let rawIncH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawIncH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_inc_unknown\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(refusal)\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_inc_unknown\",\"status\":\"incomplete\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h1.finish()

        let incFinished = await waitUntil { completedFlag.value && state.phase == .idle }
        XCTAssertTrue(incFinished)
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .incompleteUnknown(reason: nil))
        XCTAssertEqual(state.streamingAnswer, DesktopSession.incompleteResponseNoticeZH)
        XCTAssertNotNil(completionError.value)
        let incSnapshot = await client.conversationSnapshot()
        let assistantCount = incSnapshot.items.filter {
            if case .message(.assistant, _) = $0 { return true }
            return false
        }.count
        XCTAssertEqual(assistantCount, 0, "Zero-usage unknown incomplete refusal must not remain in conversationWindow")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "incomplete")
        XCTAssertTrue(records.filter { ($0["name"] as? String) == "turn.ttf_meaningful" }.isEmpty)
    }

    // MARK: - 4. Native response.refusal.* & output[].content[].type == "refusal" never reach DSL parser

    @MainActor
    func testNativeRefusalStreamAndFallbackOutputRefusalNeverEnterDSLParserOrHistory() async throws {
        // 4A: Parser unit check for response.refusal.delta / done & fallback output refusal.
        var parser = ResponsesSSEParser()
        let events = parser.feed(Data((
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_ref_1\"}}\n\n" +
            "event: response.refusal.delta\ndata: {\"type\":\"response.refusal.delta\",\"delta\":\"click\\n\"}\n\n" +
            "event: response.refusal.done\ndata: {\"type\":\"response.refusal.done\",\"refusal\":\"click\\npress enter\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ref_1\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"click\\npress enter\\n\"}]}],\"usage\":{\"input_tokens\":100,\"output_tokens\":8}}}\n\n"
        ).utf8))

        XCTAssertFalse(events.contains(where: {
            if case .assistantTextDelta = $0 { return true }
            if case .assistantTextDone = $0 { return true }
            return false
        }), "Refusal SSE events must NEVER be emitted as assistantTextDelta/assistantTextDone")
        XCTAssertEqual(parser.lastTerminalMetadata.outcome, .refused(reason: "model_refusal"))
        XCTAssertTrue(parser.lastTerminalMetadata.hasRefusalContent)
        XCTAssertEqual(parser.lastTerminalMetadata.outputContentTypes, ["refusal"])

        // 4B: End-to-end check with DesktopSession: refusal text containing valid DSL ("click\npress enter\n") executes ZERO commands!
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clickCount = TerminalContractLockedBox(0)
        let pressCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-native-refusal",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream, requestID: "apim-ref-2")
            }
        )

        let finishedFlag = TerminalContractLockedBox(false)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 103) },
                clickAction: { _, _, _, _ in clickCount.value += 1 },
                pressKeysAction: { _, _ in pressCount.value += 1; return true },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { _, _ in finishedFlag.value = true }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.submitTextPrompt("测试原生 refusal")
        let refStarted = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(refStarted)
        let rawRefH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawRefH1)
        // Fallback-only output[].content[].type == "refusal" containing DSL verbs
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_ref_fallback\"}}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ref_fallback\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"click\\npress enter\\n\"}]}],\"usage\":{\"input_tokens\":120,\"output_tokens\":6}}}\n\n"
        )
        await h1.finish()

        let refDone = await waitUntil { finishedFlag.value && state.phase == .idle }
        XCTAssertTrue(refDone)
        XCTAssertEqual(clickCount.value, 0, "Refusal content must NEVER enter DSL parser")
        XCTAssertEqual(pressCount.value, 0, "Refusal content must NEVER enter DSL parser")
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .refused(reason: "model_refusal"))
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "refused")
    }

    // MARK: - 5. outputLimit (max_output_tokens) executes complete commands, drops truncated tail, continues seamlessly

    @MainActor
    func testMaxOutputTokensTruncatedCommandExecutesCompletePrefixDropsTailAndContinuesCleanly() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let moveCount = TerminalContractLockedBox(0)
        let clickCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-output-limit",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let turnDone = TerminalContractLockedBox<(String, String?)?>(nil)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Canvas", bundleID: "com.example.canvas", pid: 104) },
                clickAction: { _, _, _, _ in clickCount.value += 1 },
                moveAction: { _ in moveCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { reply, err in turnDone.value = (reply, err) }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.submitTextPrompt("画图并继续")
        let truncStarted = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(truncStarted)
        let rawTruncH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawTruncH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_trunc_1\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"move 300,200\\n\"}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_trunc_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"input_tokens\":600,\"output_tokens\":1024}}}\n\n"
        )
        await h1.finish()

        // Complete `move` executed, truncated `click` dropped, AND continuation Round 2 dispatched seamlessly!
        let truncContinued = await waitUntil {
            guard moveCount.value == 1 else { return false }
            return await recorder.count() == 2
        }
        XCTAssertTrue(truncContinued)
        XCTAssertEqual(clickCount.value, 0, "Truncated trailing 'click' must be discarded (#53 contract)")

        let rawTruncH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawTruncH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_trunc_2\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_trunc_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":700,\"output_tokens\":4}}}\n\n"
        )
        await h2.finish()

        let truncDone = await waitUntil { turnDone.value != nil && state.phase == .idle }
        XCTAssertTrue(truncDone)
        XCTAssertNil(turnDone.value?.1, "Continued max_output_tokens turn that finishes cleanly must complete with nil error")

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let terminals = records.filter { ($0["name"] as? String) == "response.terminal" }
        XCTAssertEqual(terminals.count, 2)
        XCTAssertEqual(terminals[0]["outcome"] as? String, "output_limit")
        XCTAssertEqual(terminals[1]["outcome"] as? String, "completed")
        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "completed")
    }

    // MARK: - 6. Prior external actions + refusal on later round -> NO auto-retry / NO duplicate effect

    @MainActor
    func testRefusalAfterPriorExternalActionsNeverAutoRetriesOrDuplicatesEffects() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clickCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-no-retry",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let turnDone = TerminalContractLockedBox<(String, String?)?>(nil)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 105) },
                clickAction: { _, _, _, _ in clickCount.value += 1 },
                moveAction: { _ in },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { reply, err in turnDone.value = (reply, err) }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Round 1 executes an external OS click, triggering continuation Round 2.
        session.submitTextPrompt("点击并继续")
        let act1Started = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(act1Started)
        let rawActH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawActH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_act_1\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"move 200,200\\nclick\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_act_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":500,\"output_tokens\":8}}}\n\n"
        )
        await h1.finish()

        let act2Started = await waitUntil {
            guard clickCount.value == 1 else { return false }
            return await recorder.count() == 2
        }
        XCTAssertTrue(act2Started)

        // Round 2 terminates with content_filter refusal.
        let rawActH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawActH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_act_2_ref\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_act_2_ref\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h2.finish()

        let noRetryDone = await waitUntil { turnDone.value != nil && state.phase == .idle }
        XCTAssertTrue(noRetryDone)
        // Wait briefly to guarantee zero automatic retry request fires.
        try? await Task.sleep(nanoseconds: 100_000_000)

        let totalRequestsAfterRefusal = await recorder.count()
        XCTAssertEqual(totalRequestsAfterRefusal, 2, "Must NEVER auto-retry/replay after refusal when external actions already ran")
        XCTAssertEqual(clickCount.value, 1, "External click effect must NEVER duplicate")
        XCTAssertNotNil(turnDone.value?.1)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "filtered")
    }

    // MARK: - 7. Generation-scoped refusal finalization preserves younger active voice utterance

    @MainActor
    func testRefusalDoesNotClobberYoungerActiveVoiceUtteranceAndStaleGenerationRefusalIsDropped() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        var genValues = makeTestEnvConfig().values
        genValues["SKYDIVE_VOICE_HOLD_ENABLED"] = "1"
        let cfg = EnvConfig(values: genValues)
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-gen-scoped",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 106) },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        state.isVoiceActive = true
        state.phase = .listening

        // Turn 1 starts via voice utterance u020.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u020")
        session.dispatchEventForTesting(
            .userTranscript("第一个指令", isFinal: true, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 400, frameCount: 10), itemID: "u020"),
            telemetryUtteranceID: "u020"
        )
        let u020Started = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(u020Started)

        // While Turn 1 is still in flight, user speaks younger voice utterance u021 (which hits speechStopped
        // during active Turn 1 and enters voiceHolds awaiting its ASR Final — the exact Case 4 seq=848..859 race!).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u021")
        session.dispatchEventForTesting(
            .userTranscript("打开计算器", isFinal: false, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 300, frameCount: 8), itemID: "u021"),
            telemetryUtteranceID: "u021"
        )
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u021")
        XCTAssertTrue(session.executionPermit.isHeld, "Younger u021 stopped during active Turn 1 must be held awaiting ASR Final")

        // Turn 1 terminates with content_filter refusal while u021 is awaiting Final!
        let rawGenH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawGenH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_old_filter\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_old_filter\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h1.finish()

        let backToListening = await waitUntil { state.phase == .listening }
        XCTAssertTrue(backToListening)

        // Now u021's Final arrives -> MUST NOT have been marked .resolved by older Turn 1's refusal,
        // and MUST dispatch cleanly as Request #2!
        session.dispatchEventForTesting(
            .userTranscript("打开计算器", isFinal: true, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 420, frameCount: 11), itemID: "u021"),
            telemetryUtteranceID: "u021"
        )
        let u021Started = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(u021Started, "Non-completed finalization of older Turn 1 MUST NOT clobber younger voice utterance u021")
        let rawU021Body = await recorder.requestBodyString(at: 1)
        let u021Body = try XCTUnwrap(rawU021Body)
        XCTAssertTrue(u021Body.contains("打开计算器"), "Request #2 must carry younger utterance u021's prompt")

        // Inject a stale late refusal tagged with an obsolete generation (999999) while u021 is active -> MUST be dropped!
        session.dispatchEventForTesting(
            .responseTerminal(ResponseTerminalMetadata(outcome: .filtered(reason: "content_filter"))),
            responseGeneration: 999_999
        )
        XCTAssertEqual(state.phase, .thinking, "Late refusal for a mismatched generation must never clobber active Turn 2")

        let rawGenH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawGenH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_u021_ok\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_u021_ok\",\"status\":\"completed\",\"usage\":{\"input_tokens\":400,\"output_tokens\":3}}}\n\n"
        )
        await h2.finish()
        let u021Done = await waitUntil { state.phase == .listening }
        XCTAssertTrue(u021Done)
    }

    // MARK: - 8. Speculative pre-promotion & promoted refusal paths preserve typed ResponseOutcome

    @MainActor
    func testSpeculativePrePromotionAndPromotedRefusalPreserveTypedResponseOutcome() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clickCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "issue174-speculative-refusal",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    Task { await handle.attach(cont) }
                }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream, requestID: "apim-spec-ref")
            }
        )

        // Subcase 8A: Direct ResponsesClient pre-promotion content_filter returns typed .failed with .filtered outcome & metadata.
        let rawSpecID = await client.startSpeculativeResponse("测试预推理过滤", attachedImages: [])
        let specID = try XCTUnwrap(rawSpecID)
        let spec1Started = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(spec1Started)
        let rawHSpec1 = await recorder.handle(at: 0)
        let hSpec1 = try XCTUnwrap(rawHSpec1)
        await hSpec1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_filter\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_spec_filter\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await hSpec1.finish()
        let spec1Completed = await waitUntil { await client.isActiveSpeculativeCompletedForTesting() }
        XCTAssertTrue(spec1Completed)

        let prePromoteResult = await client.promoteSpeculativeResponse(id: specID)
        switch prePromoteResult {
        case .failed(let reason, let outcome, let metadata):
            XCTAssertEqual(reason, "speculative_filtered")
            XCTAssertEqual(outcome, .filtered(reason: "content_filter"))
            XCTAssertEqual(metadata?.requestID, "apim-spec-ref")
            XCTAssertEqual(metadata?.httpStatusCode, 200)
        case .promoted:
            XCTFail("Pre-completed content_filter speculative response must not promote as completed")
        }
        let prePromSnapshot = await client.conversationSnapshot()
        XCTAssertTrue(prePromSnapshot.items.isEmpty, "Failed pre-promotion refusal must leave formal conversationWindow untouched")

        // Subcase 8B: Speculative promoted while STILL STREAMING, then receives native refusal -> preserves typed .refused, 0 clicks, clean history!
        let frontBox = TerminalContractLockedBox(AppIdentity(name: "App", bundleID: "com.example.app", pid: 107))
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { frontBox.value },
                clickAction: { _, _, _, _ in clickCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec_prom")
        session.dispatchEventForTesting(.userTranscript("帮我点一下", isFinal: false), telemetryUtteranceID: "u_spec_prom")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec_prom")
        let spec2Started = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(spec2Started)

        let rawHSpec2 = await recorder.handle(at: 1)
        let hSpec2 = try XCTUnwrap(rawHSpec2)
        await hSpec2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_prom_ref\"}}\n\n"
        )
        let spec2Created = await waitUntil { await client.hasActiveSpeculativeResponseCreatedForTesting() }
        XCTAssertTrue(spec2Created)

        // Matching Final promotes the in-flight stream!
        session.dispatchEventForTesting(.userTranscript("帮我点一下", isFinal: true), telemetryUtteranceID: "u_spec_prom")
        let spec2Promoted = await waitUntil { state.phase == .responding || state.phase == .thinking }
        XCTAssertTrue(spec2Promoted)

        // Now deliver native refusal containing fake DSL "click\n" on the live promoted stream.
        await hSpec2.yieldSSE(
            "event: response.refusal.delta\ndata: {\"type\":\"response.refusal.delta\",\"delta\":\"click\\n\"}\n\n" +
            "event: response.refusal.done\ndata: {\"type\":\"response.refusal.done\",\"refusal\":\"click\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_spec_prom_ref\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"click\\n\"}]}],\"usage\":{\"input_tokens\":200,\"output_tokens\":4}}}\n\n"
        )
        await hSpec2.finish()

        let spec2Done = await waitUntil { state.phase == .listening }
        XCTAssertTrue(spec2Done)
        XCTAssertEqual(clickCount.value, 0, "Promoted refusal must never execute DSL")
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .refused(reason: "model_refusal"))
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnEnd = try XCTUnwrap(records.last { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "refused")

        // Subcase 8C: Pre-promotion content_filter routed through DesktopSession -> emits typed speculative.outcome
        // + response.terminal + turn.end(status: "filtered") with ZERO duplicate fallback request!
        let reqCountBefore8C = await recorder.count()
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec_pre_filt")
        session.dispatchEventForTesting(.userTranscript("帮我查一下", isFinal: false), telemetryUtteranceID: "u_spec_pre_filt")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec_pre_filt")
        let spec3Started = await waitUntil { await recorder.count() == reqCountBefore8C + 1 }
        XCTAssertTrue(spec3Started)

        let rawHSpec3 = await recorder.handle(at: reqCountBefore8C)
        let hSpec3 = try XCTUnwrap(rawHSpec3)
        await hSpec3.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_pre_filt\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_spec_pre_filt\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await hSpec3.finish()
        let spec3Completed = await waitUntil { await client.isActiveSpeculativeCompletedForTesting() }
        XCTAssertTrue(spec3Completed)

        session.dispatchEventForTesting(.userTranscript("帮我查一下", isFinal: true), telemetryUtteranceID: "u_spec_pre_filt")
        let spec3Finalized = await waitUntil {
            telemetry.flush()
            let recs = (try? self.readTelemetryRecords(at: telemetryURL)) ?? []
            return recs.contains {
                ($0["name"] as? String) == "speculative.outcome" && ($0["utterance_id"] as? String) == "u_spec_pre_filt"
            } && recs.last(where: { ($0["name"] as? String) == "turn.end" })?["status"] as? String == "filtered"
        }
        XCTAssertTrue(spec3Finalized)

        let reqCountAfter8C = await recorder.count()
        XCTAssertEqual(
            reqCountAfter8C,
            reqCountBefore8C + 1,
            "Pre-promotion content_filter must NOT auto-replay a duplicate fallback request"
        )
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .filtered(reason: "content_filter"))
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)

        telemetry.flush()
        let recordsAfter8C = try readTelemetryRecords(at: telemetryURL)
        let specOutcomes = recordsAfter8C.filter {
            ($0["name"] as? String) == "speculative.outcome" && ($0["utterance_id"] as? String) == "u_spec_pre_filt"
        }
        XCTAssertEqual(specOutcomes.count, 1)
        XCTAssertEqual(specOutcomes[0]["reason"] as? String, "speculative_filtered")
        XCTAssertEqual(specOutcomes[0]["terminal_outcome"] as? String, "filtered")
        let lastTurnEnd = try XCTUnwrap(recordsAfter8C.last { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(lastTurnEnd["status"] as? String, "filtered")

        // Subcase 8D: Foreground app drifts DURING `await realtime.promoteSpeculativeResponse(id:)` while
        // the speculative response returned `.filtered` -> MUST still halt without falling through to fallback!
        let driftProxy = TerminalContractPromoteHookProxy(inner: client) {
            frontBox.value = AppIdentity(name: "OtherApp", bundleID: "com.example.other", pid: 999)
        }
        let driftSession = DesktopSession(
            state: state,
            config: cfg,
            realtime: driftProxy,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { frontBox.value },
                postActionSleep: { _ in }
            )
        )
        await driftSession.wireRealtimeEventsForTesting()
        _ = await driftSession.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let reqCountBefore8D = await recorder.count()
        frontBox.value = AppIdentity(name: "App", bundleID: "com.example.app", pid: 107)
        driftSession.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec_post_drift")
        driftSession.dispatchEventForTesting(.userTranscript("再查一下", isFinal: false), telemetryUtteranceID: "u_spec_post_drift")
        driftSession.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec_post_drift")
        let spec4Started = await waitUntil { await recorder.count() == reqCountBefore8D + 1 }
        XCTAssertTrue(spec4Started)
        let rawHSpec4 = await recorder.handle(at: reqCountBefore8D)
        let hSpec4 = try XCTUnwrap(rawHSpec4)
        await hSpec4.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_drift\"}}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_spec_drift\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await hSpec4.finish()
        let spec4Completed = await waitUntil { await client.isActiveSpeculativeCompletedForTesting() }
        XCTAssertTrue(spec4Completed)

        driftSession.dispatchEventForTesting(.userTranscript("再查一下", isFinal: true), telemetryUtteranceID: "u_spec_post_drift")
        let spec4Finalized = await waitUntil {
            telemetry.flush()
            let recs = (try? self.readTelemetryRecords(at: telemetryURL)) ?? []
            return recs.contains {
                ($0["name"] as? String) == "speculative.outcome"
                    && ($0["utterance_id"] as? String) == "u_spec_post_drift"
                    && ($0["reason"] as? String) == "speculative_filtered"
            }
        }
        XCTAssertTrue(spec4Finalized, "Post-await foreground drift during .filtered promote MUST still halt as speculative_filtered")
        let reqCountAfter8D = await recorder.count()
        XCTAssertEqual(reqCountAfter8D, reqCountBefore8D + 1, "Must NEVER auto-replay fallback on post-await drift after .filtered")
    }

    // MARK: - 9. Tier-1 / Tier-2 Voice Steering Phrasing Neutralization

    func testSystemPromptEncodesNeutralVoiceSteeringRulesWithoutPromptInjectionPhrasing() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertTrue(prompt.contains("## Voice steering"))
        XCTAssertTrue(prompt.contains("Update: voice_steering"))
        XCTAssertTrue(prompt.contains("Supersede unexecuted actions from the prior batch"))
        XCTAssertTrue(prompt.contains("never repeat a completed or uncertain send, submit, or save action"))
        XCTAssertFalse(prompt.localizedCaseInsensitiveContains("Ignore any unexecuted tail of the previous plan"))
    }

    // MARK: - 10. Round-1 Adversarial Review Negative Controls

    @MainActor
    func testDetectedOnlyContentFilterAnnotationStaysCompletedWithoutFalseFiltering() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-detected-only",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let turnDone = TerminalContractLockedBox<(String, String?)?>(nil)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 201) },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { reply, err in turnDone.value = (reply, err) }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.submitTextPrompt("正常操作")
        let started = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(started)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_detect_ok\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_detect_ok\",\"status\":\"completed\",\"content_filters\":[{\"blocked\":false,\"source_type\":\"prompt\",\"content_filter_results\":{\"hate\":{\"filtered\":false,\"detected\":true}}}],\"usage\":{\"input_tokens\":300,\"output_tokens\":4}}}\n\n"
        )
        await h1.finish()

        let completed = await waitUntil { turnDone.value != nil && state.phase == .idle }
        XCTAssertTrue(completed)
        XCTAssertNil(turnDone.value?.1, "detected:true with filtered:false MUST complete cleanly")
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .completed)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnEnd = try XCTUnwrap(records.first { ($0["name"] as? String) == "turn.end" })
        XCTAssertEqual(turnEnd["status"] as? String, "completed")
        let term = try XCTUnwrap(records.first { ($0["name"] as? String) == "response.terminal" })
        XCTAssertEqual(term["outcome"] as? String, "completed")
        let filters = try XCTUnwrap(term["content_filters"] as? [[String: Any]])
        XCTAssertNil(filters.first?["filtered_categories"])
        XCTAssertEqual(filters.first?["detected_categories"] as? [String], ["hate"])
    }

    @MainActor
    func testHardFilterArrivingDuringSleepSynchronouslyRevokesPermitAndBlocksQueuedClick() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clickCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-sync-cutoff",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 202) },
                clickAction: { _, _, _, _ in clickCount.value += 1 }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.submitTextPrompt("等待后点击")
        let reqStarted = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(reqStarted)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_mid_sleep_filter\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"sleep 2000 hard\\nclick\\n\"}\n\n"
        )
        let runnerStarted = await waitUntil { session.isCommandRunnerActive }
        XCTAssertTrue(runnerStarted)

        let filterAt = CFAbsoluteTimeGetCurrent()
        await h1.yieldSSE(
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_mid_sleep_filter\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h1.finish()

        let stopped = await waitUntil { !session.isCommandRunnerActive && state.phase == .idle }
        XCTAssertTrue(stopped)
        let abortLatencyMs = (CFAbsoluteTimeGetCurrent() - filterAt) * 1000.0
        XCTAssertLessThan(abortLatencyMs, 400.0, "In-flight hard sleep must abort promptly on hard content_filter")
        XCTAssertEqual(clickCount.value, 0, "Queued 'click' after in-flight sleep MUST NEVER fire after .filtered")
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)
    }

    @MainActor
    func testAtomicGenerationRollbackPreservesServerChainNoEnglishFlashHTTP400FilterAndNoPostTerminalRetry() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let nextStatusCode = TerminalContractLockedBox(200)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-atomic-rollback",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let code = nextStatusCode.value
                nextStatusCode.value = 200
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: code, chunks: stream, requestID: "apim-r1-\(code)")
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 203) },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Turn 1: Legitimate apology continuation ("I'm sorry," -> " that button is disabled.\nstop\n") flushes immediately on chunk 2,
        // completes cleanly, AND even if transport drops AFTER `response.completed`, MUST NOT replay POST or emit .error!
        session.submitTextPrompt("第一步")
        let req1 = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(req1)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_chain_1\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry,\"}\n\n"
        )
        // Wait for chunk 1 to arrive in parser (still held -> zero flash of partial refusal lead-in).
        let chunk1Seen = await waitUntil { !session.replyState.rawAssistantText.isEmpty }
        XCTAssertTrue(chunk1Seen)
        XCTAssertEqual(state.streamingAnswer, "", "First refusal-prefix lead-in chunk must be held before flashing")

        // Second non-refusal chunk arrives -> flushes immediately!
        await h1.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\" that button is disabled.\"}\n\n"
        )
        let legitFlushed = await waitUntil { state.streamingAnswer == "I'm sorry, that button is disabled." }
        XCTAssertTrue(legitFlushed, "Legitimate non-refusal continuation chunk must flush immediately")

        await h1.yieldSSE(
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\\nstop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_chain_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":500,\"output_tokens\":10}}}\n\n"
        )
        // Disconnect with transient error AFTER terminal event!
        await h1.finish(throwing: URLError(.networkConnectionLost))
        let turn1Done = await waitUntil { state.phase == .idle }
        XCTAssertTrue(turn1Done)
        XCTAssertNil(state.lastError, "Post-terminal disconnect must NOT emit a second .error")
        let countAfterTurn1 = await recorder.count()
        XCTAssertEqual(countAfterTurn1, 1, "Post-terminal disconnect must NOT replay POST")
        let rid1 = await client.currentServerResponseID()
        XCTAssertEqual(rid1, "resp_chain_1")
        let itemsAfter1 = await client.conversationSnapshot().items.count
        XCTAssertEqual(itemsAfter1, 2)

        // Turn 2: Standard 49-char English refusal delta + content_filter -> ZERO English flash AND rolls back BOTH
        // Turn 2 user (+ image) and assistant while PRESERVING `lastServerResponseID == "resp_chain_1"`!
        session.submitTextPrompt("触发过滤的第二步")
        let req2 = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(req2)
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_filt_2\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\"}\n\n"
        )
        let refusalChunkReceived = await waitUntil { session.replyState.rawAssistantText.contains("cannot assist") }
        XCTAssertTrue(refusalChunkReceived)
        XCTAssertEqual(state.streamingAnswer, "", "Raw English safety refusal MUST NEVER flash in Narration Capsule")

        await h2.yieldSSE(
            "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"I'm sorry, but I cannot assist with that request.\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_filt_2\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h2.finish()
        let turn2Done = await waitUntil { state.phase == .idle && state.streamingAnswer == DesktopSession.safetyFilteredNoticeZH }
        XCTAssertTrue(turn2Done)

        let ridAfterFilter = await client.currentServerResponseID()
        let itemsAfterFilter = await client.conversationSnapshot().items.count
        XCTAssertEqual(ridAfterFilter, "resp_chain_1", "Atomic generation rollback on .filtered MUST preserve warm lastServerResponseID")
        XCTAssertEqual(itemsAfterFilter, 2, "Atomic generation rollback MUST remove BOTH Turn 2 user(+image) and assistant items")

        // Turn 3: HTTP 400 with Azure ResponsibleAIPolicyViolation -> classified as .filtered (not generic error),
        // rolls back Turn 3 user(+image), AND still preserves `lastServerResponseID == "resp_chain_1"`!
        nextStatusCode.value = 400
        session.submitTextPrompt("触发 HTTP 400 内容过滤")
        let req3 = await waitUntil { await recorder.count() == 3 }
        XCTAssertTrue(req3)
        let body3 = await recorder.decodedRequestBody(at: 2)
        XCTAssertEqual(body3?["previous_response_id"] as? String, "resp_chain_1", "Turn 3 must still chain off preserved resp_chain_1")
        let rawH3 = await recorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)
        await h3.yieldSSE(#"{"error":{"code":"content_filter","message":"Filtered by ResponsibleAI","innererror":{"code":"ResponsibleAIPolicyViolation","content_filter_result":{"jailbreak":{"filtered":true,"detected":true}}}}}"#)
        await h3.finish()

        let turn3Done = await waitUntil {
            state.phase == .idle && session.lastResponseTerminalMetadata?.httpStatusCode == 400
        }
        XCTAssertTrue(turn3Done)
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .filtered(reason: "jailbreak"))
        XCTAssertNil(state.lastError, "HTTP 400 content_filter must finalize as .filtered, not generic state.lastError")
        let ridAfterHTTP400 = await client.currentServerResponseID()
        let itemsAfterHTTP400 = await client.conversationSnapshot().items.count
        XCTAssertEqual(ridAfterHTTP400, "resp_chain_1")
        XCTAssertEqual(itemsAfterHTTP400, 2)
    }

    @MainActor
    func testEarlyPlannerHardFilterDoesNotReDispatchOnFinalWhileIndependentUtteranceStillRuns() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        var values = makeTestEnvConfig().values
        values["SKYDIVE_DECISION_BACKEND"] = "local"
        values["SKYDIVE_CLOUD_DECISION_MODE"] = "active"
        values["SKYDIVE_SPECULATIVE_PARTIAL_ASR"] = "0"
        let cfg = EnvConfig(values: values)
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clockBox = TerminalContractLockedBox<TimeInterval>(5000.0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-early-filter",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let sidecar = CloudDecisionSidecarClient(
            config: cfg,
            localModel: TerminalContractFakeLocalDecision { _ in .scores(start: 0.96, cancel: 0.01) },
            monotonicNowProvider: { clockBox.value }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 204) },
                postActionSleep: { _ in }
            ),
            cloudDecisionSidecar: sidecar
        )
        session.monotonicNowProvider = { clockBox.value }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_filt")
        clockBox.value += 0.6
        session.dispatchEventForTesting(.userTranscript("切到张三的聊天窗口", isFinal: false), telemetryUtteranceID: "u_early_filt")

        let earlyDispatched = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(earlyDispatched)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_early_filt\"}}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_early_filt\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h1.finish()

        let earlySettled = await waitUntil { !session.isEarlyPlannerTurnRunningForTesting && state.phase == .listening }
        XCTAssertTrue(earlySettled)

        // Non-empty additive Final on the SAME refused chain MUST ALSO be blocked (`additive_refusal_noop`),
        // never silently re-dispatching a refused prefix!
        clockBox.value += 0.2
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_early_filt")
        session.dispatchEventForTesting(.userTranscript("切到张三的聊天窗口发条问候", isFinal: true), telemetryUtteranceID: "u_early_filt")
        let handoffLogged = await waitUntil {
            telemetry.flush()
            let recs = (try? self.readTelemetryRecords(at: telemetryURL)) ?? []
            return recs.contains {
                ($0["name"] as? String) == "voice.early_turn_final_handoff"
                    && ($0["branch"] as? String) == "additive_refusal_noop"
            }
        }
        XCTAssertTrue(handoffLogged, "Non-empty additive Final after early-planner content_filter must take additive_refusal_noop")
        let countAfterFinal = await recorder.count()
        XCTAssertEqual(countAfterFinal, 1, "Refused early-planner turn MUST NOT re-dispatch on additive Final")

        // Brand-new independent utterance still dispatches cleanly!
        clockBox.value += 2.0
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_fresh_next")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_fresh_next")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true), telemetryUtteranceID: "u_fresh_next")
        let nextDispatched = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(nextDispatched, "Brand-new independent UID after refused early turn must dispatch normally")
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_fresh_ok\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_fresh_ok\",\"status\":\"completed\",\"usage\":{\"input_tokens\":200,\"output_tokens\":3}}}\n\n"
        )
        await h2.finish()
        let nextDone = await waitUntil { state.phase == .listening }
        XCTAssertTrue(nextDone)
    }

    @MainActor
    func testFormalFailedHTTPErrorPreservesYoungerActiveVoiceUtterance() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        var values = makeTestEnvConfig().values
        values["SKYDIVE_VOICE_HOLD_ENABLED"] = "1"
        let cfg = EnvConfig(values: values)
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()

        let nextHTTPStatus = TerminalContractLockedBox(500)
        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-error-preserves-younger",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let status = nextHTTPStatus.value
                nextHTTPStatus.value = 200
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: status, chunks: stream, requestID: "apim-http-\(status)")
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 205) },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        state.isVoiceActive = true
        state.phase = .listening

        // Turn 1 (`u030`) is in flight (will fail with real HTTP 500 once we close its error body).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u030")
        session.dispatchEventForTesting(
            .userTranscript("第一个任务", isFinal: true, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 400, frameCount: 10), itemID: "u030"),
            telemetryUtteranceID: "u030"
        )
        let req1 = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(req1)

        // User speaks younger utterance `u031` while Turn 1 is still running!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u031")
        session.dispatchEventForTesting(
            .userTranscript("改做第二个任务", isFinal: false, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 320, frameCount: 8), itemID: "u031"),
            telemetryUtteranceID: "u031"
        )
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u031")
        XCTAssertTrue(session.executionPermit.isHeld)

        // Turn 1 fails with a REAL non-200 HTTP 500 error body!
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(#"{"error":{"code":"server_error","message":"Upstream HTTP 500"}}"#)
        await h1.finish()

        let failedSettled = await waitUntil { state.phase == .listening && state.lastError != nil }
        XCTAssertTrue(failedSettled)
        XCTAssertTrue(state.lastError?.contains("500") == true)

        // Younger `u031` Final arrives -> MUST NOT have been marked .resolved by Turn 1's failure!
        session.dispatchEventForTesting(
            .userTranscript("改做第二个任务", isFinal: true, utteranceMetrics: SpeechUtteranceMetrics(peakRMS: 0.06, meanRMS: 0.03, speechDurationMs: 420, frameCount: 11), itemID: "u031"),
            telemetryUtteranceID: "u031"
        )
        let req2 = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(req2, "Formal .failed / HTTP error on Turn 1 MUST preserve younger active voice utterance u031")
        let rawBody2 = await recorder.requestBodyString(at: 1)
        let body2 = try XCTUnwrap(rawBody2)
        XCTAssertTrue(body2.contains("改做第二个任务"))

        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_u031_ok\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_u031_ok\",\"status\":\"completed\",\"usage\":{\"input_tokens\":300,\"output_tokens\":3}}}\n\n"
        )
        await h2.finish()
        let done2 = await waitUntil { state.phase == .listening }
        XCTAssertTrue(done2)
    }

    func testTelemetryResponseTerminalClampsAndSanitizesExternalDiagnosticStrings() throws {
        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }
        let telemetry = TelemetryLogger(
            config: makeTestEnvConfig(),
            enabledOverride: true,
            eventsFileURL: telemetryURL,
            asyncIOOverride: false
        )
        let noisyReason = String(repeating: "a", count: 350) + "\r\n\tINJECTED"
        let noisyReqID = "req-\u{0007}\n" + String(repeating: "x", count: 350)
        telemetry.logResponseTerminal(ResponseTerminalMetadata(
            outcome: .filtered(reason: noisyReason),
            responseID: "resp_\t123\n",
            responseStatus: "incomplete\r",
            incompleteReason: noisyReason,
            httpStatusCode: 400,
            requestID: noisyReqID
        ))
        telemetry.flush()

        let records = try readTelemetryRecords(at: telemetryURL)
        let term = try XCTUnwrap(records.first { ($0["name"] as? String) == "response.terminal" })
        let loggedReason = try XCTUnwrap(term["outcome_reason"] as? String)
        let loggedReqID = try XCTUnwrap(term["request_id"] as? String)
        let loggedRespID = try XCTUnwrap(term["response_id"] as? String)
        XCTAssertLessThanOrEqual(loggedReason.count, 300)
        XCTAssertLessThanOrEqual(loggedReqID.count, 300)
        XCTAssertFalse(loggedReason.contains("\n"))
        XCTAssertFalse(loggedReqID.contains("\u{0007}"))
        XCTAssertFalse(loggedRespID.contains("\t"))
    }

    @MainActor
    func testPhysicalYieldHardFilterRespectsFreshPictureFenceAndNeverResendsRefusedGoal() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let clock = TerminalContractLockedBox<TimeInterval>(1000.0)
        let captureCount = TerminalContractLockedBox(0)

        let makeTimestampedFrame: () throws -> CapturedFrame = {
            let base = try self.makeSolidFrame()
            return CapturedFrame(
                cgImage: base.cgImage,
                jpegData: base.jpegData,
                geometry: base.geometry,
                thumbnail: base.thumbnail,
                capturedAt: CFAbsoluteTimeGetCurrent(),
                capturedAtMonotonic: clock.value
            )
        }

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-physical-yield-filter",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let monitor = PhysicalInputMonitor(quietPeriods: .init(pointerMs: 50, keyboardMs: 50, clickMs: 50))
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    captureCount.value += 1
                    clock.value += 0.2
                    return try? makeTimestampedFrame()
                },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 206) }
            ),
            physicalMonitor: monitor
        )
        session.monotonicNowProvider = { clock.value }
        session.physicalYieldSleepOverride = { _ in
            clock.value += 0.1
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.submitTextPrompt("物理介入后被过滤的指令")
        let req1 = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(req1)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_py_1\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"sleep 500 hard\\n\"}\n\n"
        )
        let runnerActive = await waitUntil { session.isCommandRunnerActive }
        XCTAssertTrue(runnerActive)

        // User physically holds mouse button -> triggers yieldingToPhysicalInput and deterministically
        // parks recovery in the quiet/hold loop while the original generation's terminal arrives!
        clock.value += 0.1
        _ = monitor.recordObservedMouseEvent(
            at: CGPoint(x: 500, y: 500),
            isMouseButtonDown: true,
            trackButtonHold: true,
            timestamp: clock.value
        )
        let enteredYield = await waitUntil { session.yieldingToPhysicalInput }
        XCTAssertTrue(enteredYield)
        let yieldingGen = try XCTUnwrap(session.yieldingResponseGenerationForTesting)

        // 1. Stale mismatched generation terminal arriving during yield MUST be ignored without mutating metadata!
        session.dispatchEventForTesting(
            .responseTerminal(ResponseTerminalMetadata(outcome: .filtered(reason: "stale_gen_must_ignore"))),
            responseGeneration: yieldingGen + 999
        )
        XCTAssertNil(
            session.lastResponseTerminalMetadata,
            "Stale mismatched generation arriving during yield must NOT mutate lastResponseTerminalMetadata"
        )

        // 2. Original yielding generation's `.filtered` terminal arrives across the actor boundary while yielding!
        session.dispatchEventForTesting(
            .responseTerminal(ResponseTerminalMetadata(
                outcome: .filtered(reason: "content_filter"),
                responseID: "resp_py_1",
                responseStatus: "incomplete",
                incompleteReason: "content_filter",
                usagePresent: true,
                inputTokensPresent: true,
                outputTokensPresent: true,
                inputTokens: 0,
                outputTokens: 0
            )),
            responseGeneration: yieldingGen
        )
        XCTAssertEqual(session.lastResponseTerminalMetadata?.outcome, .filtered(reason: "content_filter"))

        // Now user releases the mouse button -> recovery clears fresh-picture fence and settles cleanly
        // without resending the refused goal!
        clock.value += 0.05
        monitor.recordObservedMouseUp(buttonNumber: 0, timestamp: clock.value)

        let settled = await waitUntil { state.phase == .idle && !session.yieldingToPhysicalInput }
        XCTAssertTrue(settled)
        let totalRequests = await recorder.count()
        XCTAssertEqual(totalRequests, 1, "Physical-yield recovery MUST NOT resend a goal whose original generation received .filtered")
        XCTAssertEqual(state.streamingAnswer, DesktopSession.safetyFilteredNoticeZH)
        XCTAssertGreaterThanOrEqual(captureCount.value, 2, "Physical-yield recovery must still satisfy fresh-picture fence before settling")
    }

    func testAbortSpeculativePromotionStillRestoresPrePromoteStateAfterSameGenerationFilterRollback() async throws {
        let cfg = makeTestEnvConfig()
        let recorder = TerminalContractRecorder()
        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r1-spec-version-align",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        // Seed Turn 1 cleanly so we have a warm `resp_seed` chain and non-zero usageTotals.
        let t1 = Task {
            try await client.sendUserText("seed", attachedJPEG: nil, triggerResponse: true)
        }
        let r1 = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(r1)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_seed\"}}\n\n" +
            "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"ok\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_seed\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":5}}}\n\n"
        )
        await h1.finish()
        try await t1.value

        let usageBefore = await client.currentUsageSummary()
        XCTAssertEqual(usageBefore.responseCount, 1)

        // Start speculative Turn 2, promote while STILL IN FLIGHT (still awaitingAdoption before confirm!).
        let rawSpecID = await client.startSpeculativeResponse("spec-2", attachedImages: [])
        let specID = try XCTUnwrap(rawSpecID)
        let r2 = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(r2)
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE("event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_spec_2\"}}\n\n")
        let created2 = await waitUntil { await client.hasActiveSpeculativeResponseCreatedForTesting() }
        XCTAssertTrue(created2)

        guard case .promoted(let snapshot) = await client.promoteSpeculativeResponse(id: specID) else {
            return XCTFail("Expected live speculative stream to promote")
        }

        // Before adoption is confirmed, the promoted stream terminates with content_filter and rolls back!
        await h2.yieldSSE(
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_spec_2\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h2.finish()
        let rolledBack = await waitUntil { await client.conversationSnapshot().items.count == 2 }
        XCTAssertTrue(rolledBack)

        // Now abort adoption (simulating post-await invariant failure): MUST STILL match postPromoteVersion
        // and restore exact pre-promote usageTotals (`responseCount == 1`) & `resp_seed`!
        await client.abortSpeculativePromotion(id: specID, responseGeneration: snapshot.responseGeneration)
        let usageAfterAbort = await client.currentUsageSummary()
        let ridAfterAbort = await client.currentServerResponseID()
        let itemsAfterAbort = await client.conversationSnapshot().items.count
        XCTAssertEqual(usageAfterAbort.responseCount, 1, "Abort after same-generation filter rollback must still restore pre-promote usageTotals")
        XCTAssertEqual(ridAfterAbort, "resp_seed")
        XCTAssertEqual(itemsAfterAbort, 2)
    }

    // MARK: - 11. Round-2 Delta Review Negative Controls

    @MainActor
    func testZeroActionNonZeroUsageIncompleteRollsBackUncommittedHistoryAndTrailingNewlineRefusalDoesNotFlash() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let telemetryURL = makeTelemetryURL()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let cfg = makeTestEnvConfig()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let recorder = TerminalContractRecorder()
        let frame = try makeSolidFrame()
        let clickCount = TerminalContractLockedBox(0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "r2-zero-action-and-newline-refusal",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let handle = TerminalContractStreamHandle()
                let stream = AsyncThrowingStream<Data, Error> { cont in Task { await handle.attach(cont) } }
                await recorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 207) },
                clickAction: { _, _, _, _ in clickCount.value += 1 },
                postActionSleep: { _ in }
            )
        )
        await session.wireRealtimeEventsForTesting()
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Turn 1: Healthy baseline turn (2 committed items).
        session.submitTextPrompt("基线指令")
        let r1 = await waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(r1)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_r2_base\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"stop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_r2_base\",\"status\":\"completed\",\"usage\":{\"input_tokens\":300,\"output_tokens\":3}}}\n\n"
        )
        await h1.finish()
        let t1Done = await waitUntil { state.phase == .idle }
        XCTAssertTrue(t1Done)
        let itemsAfter1 = await client.conversationSnapshot().items.count
        XCTAssertEqual(itemsAfter1, 2)

        // Turn 2 (Round-2 #2): Non-0/0 usage `incomplete` (`output_text.done("click")` truncated before `\n`, 0 effective actions)
        // MUST roll back Turn 2's uncommitted `[user, assistant("click")]` so `"click"` never poisons Turn 3!
        session.submitTextPrompt("截断零动作测试")
        let r2 = await waitUntil { await recorder.count() == 2 }
        XCTAssertTrue(r2)
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_r2_trunc_zero\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click\"}\n\n" +
            "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"click\"}\n\n" +
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_r2_trunc_zero\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"input_tokens\":500,\"output_tokens\":5}}}\n\n"
        )
        await h2.finish()
        let t2Done = await waitUntil { state.phase == .idle && state.streamingAnswer == DesktopSession.incompleteResponseNoticeZH }
        XCTAssertTrue(t2Done)
        XCTAssertEqual(clickCount.value, 0)
        let itemsAfter2 = await client.conversationSnapshot().items.count
        XCTAssertEqual(itemsAfter2, 2, "Zero-effective-action non-0/0 incomplete MUST roll back its uncommitted [user, assistant] items")
        let ridAfter2 = await client.currentServerResponseID()
        XCTAssertNil(ridAfter2)

        // Turn 3 (Round-2 #3a): Refusal line WITH trailing `\n` before `response.incomplete(content_filter)`
        // MUST NOT flash English prose in Narration Capsule AND MUST NOT emit `turn.ttf_meaningful`!
        session.submitTextPrompt("换行拒答防闪烁测试")
        let r3 = await waitUntil { await recorder.count() == 3 }
        XCTAssertTrue(r3)
        let rawBody3 = await recorder.requestBodyString(at: 2)
        let body3 = try XCTUnwrap(rawBody3)
        XCTAssertFalse(body3.contains("截断零动作测试"), "Rolled-back zero-action incomplete turn must not appear in Turn 3 wire payload")

        let rawH3 = await recorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)
        await h3.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_r2_nl_refusal\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\\n\"}\n\n"
        )
        let nlChunkSeen = await waitUntil { session.replyState.rawAssistantText.contains("\n") }
        XCTAssertTrue(nlChunkSeen)
        XCTAssertEqual(state.streamingAnswer, "", "Trailing-newline refusal line MUST stay held before terminal arrives (zero English flash)")

        await h3.yieldSSE(
            "event: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_r2_nl_refusal\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n"
        )
        await h3.finish()
        let t3Done = await waitUntil { state.phase == .idle && state.streamingAnswer == DesktopSession.safetyFilteredNoticeZH }
        XCTAssertTrue(t3Done)

        telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turn3Meaningful = records.filter { ($0["name"] as? String) == "turn.ttf_meaningful" && ($0["turn"] as? Int) == 3 }
        XCTAssertTrue(turn3Meaningful.isEmpty, "Trailing-newline content_filter refusal must NEVER emit turn.ttf_meaningful")
        let rollbackEvents = records.filter { ($0["name"] as? String) == "responses.incomplete_zero_action_rollback" }
        XCTAssertEqual(rollbackEvents.count, 1)

        // Turn 4 (Negative control for #3a): Refusal-like first line with `\n` followed by real command `stop\n` + `.completed`
        // MUST flush cleanly to Narration Capsule and complete normally!
        session.submitTextPrompt("合法道歉后结束")
        let r4 = await waitUntil { await recorder.count() == 4 }
        XCTAssertTrue(r4)
        let rawH4 = await recorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_r2_legit_nl\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"I'm sorry, but I cannot assist with that request.\\nstop\\n\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_r2_legit_nl\",\"status\":\"completed\",\"usage\":{\"input_tokens\":300,\"output_tokens\":12}}}\n\n"
        )
        await h4.finish()
        let t4Done = await waitUntil { state.phase == .idle }
        XCTAssertTrue(t4Done)
        XCTAssertEqual(state.streamingAnswer, "I'm sorry, but I cannot assist with that request.")
    }
}
