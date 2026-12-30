import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Helpers

private actor EventCollector {
    private(set) var events: [RealtimeEvent] = []
    private var deltaWaiter: CheckedContinuation<Void, Never>?

    func append(_ event: RealtimeEvent) {
        events.append(event)
        if case .assistantTextDelta = event, let waiter = deltaWaiter {
            deltaWaiter = nil
            waiter.resume()
        }
    }

    func waitForFirstDelta() async {
        if events.contains(where: {
            if case .assistantTextDelta = $0 { return true }
            return false
        }) {
            return
        }
        await withCheckedContinuation { cont in
            deltaWaiter = cont
        }
    }
}

private actor RequestRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
    }

    func count() -> Int {
        requests.count
    }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { req in
            let body = try XCTUnwrap(req.httpBody)
            let obj = try JSONSerialization.jsonObject(with: body, options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }
}

private actor AudioSinkRecorder {
    private(set) var chunks: [Data] = []

    func append(_ data: Data) {
        chunks.append(data)
    }
}

private actor CancellationProbe {
    private(set) var didTerminate = false
    private var termWaiter: CheckedContinuation<Void, Never>?

    func markTerminated() {
        didTerminate = true
        if let w = termWaiter {
            termWaiter = nil
            w.resume()
        }
    }

    func waitForTermination() async {
        if didTerminate { return }
        await withCheckedContinuation { cont in
            termWaiter = cont
        }
    }
}

// MARK: - ResponsesClientTests

final class ResponsesClientTests: XCTestCase {

    // MARK: 1. Endpoint Normalization

    func testEndpointNormalizationAndNoDoubleAppend() throws {
        // Normalize .cognitiveservices.azure.com -> .openai.azure.com
        let fromCogSvc = try ResponsesClient.resolveEndpointURL(
            from: "https://example-resource.cognitiveservices.azure.com/"
        )
        XCTAssertEqual(
            fromCogSvc.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        // Preserve .openai.azure.com host
        let fromOpenAI = try ResponsesClient.resolveEndpointURL(
            from: "https://example-resource.openai.azure.com"
        )
        XCTAssertEqual(
            fromOpenAI.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        // Never double-append /openai/v1/responses (with or without trailing slash)
        let alreadyFull = try ResponsesClient.resolveEndpointURL(
            from: "https://example-resource.openai.azure.com/openai/v1/responses"
        )
        XCTAssertEqual(
            alreadyFull.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        let alreadyFullTrailingSlash = try ResponsesClient.resolveEndpointURL(
            from: "https://example-resource.cognitiveservices.azure.com/openai/v1/responses/"
        )
        XCTAssertEqual(
            alreadyFullTrailingSlash.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        // Handle /openai/v1 prefix cleanly
        let fromV1 = try ResponsesClient.resolveEndpointURL(
            from: "https://example-resource.openai.azure.com/openai/v1/"
        )
        XCTAssertEqual(
            fromV1.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        // Handle bare host without scheme
        let bareHost = try ResponsesClient.resolveEndpointURL(
            from: "example-resource.cognitiveservices.azure.com"
        )
        XCTAssertEqual(
            bareHost.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )

        // Explicit endpointURL preserves explicit host & port without rewriting
        let explicitFoundry = try ResponsesClient.resolveEndpointURL(
            config: EnvConfig(values: [:]),
            explicitURL: URL(string: "https://custom-foundry.services.ai.azure.com")!
        )
        XCTAssertEqual(
            explicitFoundry.absoluteString,
            "https://custom-foundry.services.ai.azure.com/openai/v1/responses"
        )

        let explicitLocal = try ResponsesClient.resolveEndpointURL(
            config: EnvConfig(values: [:]),
            explicitURL: URL(string: "http://127.0.0.1:8080/openai/v1/responses")!
        )
        XCTAssertEqual(
            explicitLocal.absoluteString,
            "http://127.0.0.1:8080/openai/v1/responses"
        )

        // Missing credentials throws AuthError.missingCredentials
        XCTAssertThrowsError(
            try ResponsesClient.resolveEndpointURL(config: EnvConfig(values: [:]), explicitURL: nil)
        ) { error in
            guard case AuthError.missingCredentials = error else {
                XCTFail("Expected AuthError.missingCredentials, got \(error)")
                return
            }
        }
    }

    // MARK: 2. Reasoning Effort Safety & Prompt-Cache Locking

    func testReasoningEffortExcludesMinimalAndLocksRecommendedEffortToNone() {
        XCTAssertNil(
            ResponsesReasoningEffort(rawValue: "minimal"),
            "Live Azure Responses endpoint rejects 'minimal' with HTTP 400; it must never be constructible"
        )
        XCTAssertEqual(
            ResponsesReasoningEffort.allCases.map(\.rawValue),
            ["none", "low", "medium", "high"]
        )
        XCTAssertFalse(ResponsesReasoningEffort.allCases.map(\.rawValue).contains("minimal"))

        XCTAssertEqual(ResponsesClient.recommendedEffort(isRetry: false, multiStepHint: false), .none)
        XCTAssertEqual(ResponsesClient.recommendedEffort(isRetry: true, multiStepHint: false), .none)
        XCTAssertEqual(ResponsesClient.recommendedEffort(isRetry: false, multiStepHint: true), .none)
        XCTAssertEqual(ResponsesClient.recommendedEffort(isRetry: true, multiStepHint: true), .none)
    }

    // MARK: 3. Request Payload Contract & Headers

    func testRequestJSONContractAndHeaders() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-azure-key"
        ])
        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_WIRE_SYSTEM_PROMPT",
            sessionID: "sess42",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false)
        )

        XCTAssertEqual(client.recommendedEffort(isRetry: false, multiStepHint: false), .none)
        XCTAssertEqual(client.recommendedEffort(isRetry: true, multiStepHint: false), .none)

        try await client.sendUserText("你好", attachedJPEG: nil, triggerResponse: false)

        let reqNone = try await client.buildURLRequest()
        XCTAssertEqual(reqNone.httpMethod, "POST")
        XCTAssertEqual(
            reqNone.url?.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )
        XCTAssertEqual(reqNone.value(forHTTPHeaderField: "api-key"), "test-azure-key")
        XCTAssertEqual(reqNone.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(reqNone.value(forHTTPHeaderField: "Accept"), "text/event-stream")

        let payloadNone = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(reqNone.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(payloadNone["model"] as? String, "gpt-4.1")
        XCTAssertEqual(payloadNone["instructions"] as? String, "STATIC_WIRE_SYSTEM_PROMPT")
        XCTAssertEqual(payloadNone["stream"] as? Bool, true)
        XCTAssertEqual(payloadNone["store"] as? Bool, true)
        XCTAssertEqual(payloadNone["max_output_tokens"] as? Int, 1024)
        XCTAssertNil(payloadNone["previous_response_id"], "First turn must not send previous_response_id")
        XCTAssertEqual(payloadNone["prompt_cache_key"] as? String, "skydive-responses-sess42")
        let reasoningNone = try XCTUnwrap(payloadNone["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoningNone["effort"] as? String, "none")
        XCTAssertNil(payloadNone["tools"], "Default wire/text mode must omit tools")
        XCTAssertNil(payloadNone["audio"], "Pure text/DSL streaming must have zero audio config")
        XCTAssertNil(payloadNone["voice"])
        XCTAssertNil(payloadNone["modalities"])

        // Switch effort to .low (Wire mode always omits function_call tools)
        await client.setReasoningEffort(.low)
        let payloadLow = try await client.buildRequestPayload()
        let reasoningLow = try XCTUnwrap(payloadLow["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoningLow["effort"] as? String, "low")
        XCTAssertEqual(payloadLow["max_output_tokens"] as? Int, 1024)
        XCTAssertNil(payloadLow["tools"])
        XCTAssertNil(payloadLow["tool_choice"])

        let limitKey = "SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS"
        XCTAssertEqual(cfg.responsesMaxOutputTokens, 1024)
        XCTAssertEqual(EnvConfig(values: [limitKey: "1"]).responsesMaxOutputTokens, 16)
        XCTAssertEqual(EnvConfig(values: [limitKey: "99999"]).responsesMaxOutputTokens, 16_384)
        for invalid in ["", " ", "0", "-1", "1.5", "invalid", "\(Int.max)0"] {
            XCTAssertEqual(EnvConfig(values: [limitKey: invalid]).responsesMaxOutputTokens, 1024, "Invalid limit: \(invalid)")
        }
        let customCfg = EnvConfig(values: [limitKey: " 2048 "])
        XCTAssertEqual(customCfg.responsesMaxOutputTokens, 2048)
        let customClient = ResponsesClient(
            config: customCfg,
            telemetry: TelemetryLogger(config: customCfg, enabledOverride: false)
        )
        let customPayload = try await customClient.buildRequestPayload()
        XCTAssertEqual(customPayload["max_output_tokens"] as? Int, 2048)

        // Verify Entra Bearer header injection works cleanly
        let bearerClient = ResponsesClient(
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com"]),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["Authorization": "Bearer entra-test-token"] }
        )
        let bearerReq = try await bearerClient.buildURLRequest()
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "Authorization"), "Bearer entra-test-token")
    }

    // MARK: 4. ResponsesConversationWindow Sliding Screenshot Pruning

    func testConversationWindowPrunesOlderScreenshotsPreservingTextAndAlignment() throws {
        var window = ResponsesConversationWindow(
            instructions: "STATIC_INSTRUCTIONS",
            sessionID: "cache01",
            maxRetainedScreenshots: 2
        )

        let img1 = Data("jpeg-frame-1".utf8)
        let img2 = Data("jpeg-frame-2".utf8)
        let img3 = Data("jpeg-frame-3".utf8)
        let img4 = Data("jpeg-frame-4".utf8)

        window.appendUserMessage(text: "Turn 1 user prompt", jpegData: img1, imageDetail: .low)
        window.appendAssistantText("Turn 1 assistant reply")
        window.appendUserMessage(text: "Turn 2 user prompt", jpegData: img2, imageDetail: .auto)
        window.appendAssistantText("Turn 2 assistant reply")
        window.appendUserMessage(text: "Turn 3 user prompt", jpegData: img3, imageDetail: .high)
        window.appendAssistantText("Turn 3 assistant reply")
        window.appendScreenAttachment(jpegData: img4, caption: "Turn 4 fresh frame", detail: .high)

        XCTAssertEqual(window.retainedScreenshotCount, 2)
        XCTAssertEqual(window.prunedScreenshotCount, 2)
        XCTAssertEqual(window.instructions, "STATIC_INSTRUCTIONS")
        XCTAssertEqual(window.promptCacheKey, "skydive-responses-cache01")

        let serialized = window.serializedInput()
        XCTAssertEqual(serialized.count, 7, "All 7 turns must remain aligned in exact chronological order")

        // Turn 1: uncaptioned image placed first for visual KV prefix alignment; img1 replaced in-place with pruned marker
        let t1Content = try XCTUnwrap(serialized[0]["content"] as? [[String: Any]])
        XCTAssertEqual(serialized[0]["role"] as? String, "user")
        XCTAssertEqual(t1Content.count, 2)
        XCTAssertEqual(t1Content[0]["type"] as? String, "input_text")
        XCTAssertEqual(t1Content[0]["text"] as? String, ResponsesConversationWindow.prunedScreenshotMarker)
        XCTAssertEqual(t1Content[1]["type"] as? String, "input_text")
        XCTAssertEqual(t1Content[1]["text"] as? String, "Turn 1 user prompt")

        // Turn 2: assistant prior turn serialized as output_text
        let t2Content = try XCTUnwrap(serialized[1]["content"] as? [[String: Any]])
        XCTAssertEqual(serialized[1]["role"] as? String, "assistant")
        XCTAssertEqual(t2Content[0]["type"] as? String, "output_text")
        XCTAssertEqual(t2Content[0]["text"] as? String, "Turn 1 assistant reply")

        // Turn 3 (index 2): uncaptioned img2 replaced in-place with pruned marker before user text
        let t3Content = try XCTUnwrap(serialized[2]["content"] as? [[String: Any]])
        XCTAssertEqual(t3Content[0]["type"] as? String, "input_text")
        XCTAssertEqual(t3Content[0]["text"] as? String, ResponsesConversationWindow.prunedScreenshotMarker)
        XCTAssertEqual(t3Content[1]["text"] as? String, "Turn 2 user prompt")

        // Turn 5 (index 4): uncaptioned img3 retained first with high detail before user text
        let t5Content = try XCTUnwrap(serialized[4]["content"] as? [[String: Any]])
        XCTAssertEqual(t5Content[0]["type"] as? String, "input_image")
        XCTAssertEqual(
            t5Content[0]["image_url"] as? String,
            "data:image/jpeg;base64,\(img3.base64EncodedString())"
        )
        XCTAssertEqual(t5Content[0]["detail"] as? String, "high")
        XCTAssertEqual(t5Content[1]["text"] as? String, "Turn 3 user prompt")

        // Turn 7 (index 6): img4 retained with high detail
        let t7Content = try XCTUnwrap(serialized[6]["content"] as? [[String: Any]])
        XCTAssertEqual(t7Content[0]["text"] as? String, "Turn 4 fresh frame")
        XCTAssertEqual(t7Content[1]["type"] as? String, "input_image")
        XCTAssertEqual(
            t7Content[1]["image_url"] as? String,
            "data:image/jpeg;base64,\(img4.base64EncodedString())"
        )
        XCTAssertEqual(t7Content[1]["detail"] as? String, "high")

        // Total input_image parts across entire input array must equal 2
        let totalImages = serialized.reduce(into: 0) { acc, item in
            let parts = (item["content"] as? [[String: Any]]) ?? []
            acc += parts.filter { ($0["type"] as? String) == "input_image" }.count
        }
        XCTAssertEqual(totalImages, 2)
    }

    func testConversationWindowDefaultsToAppendOnlyImmutablePrefixForPromptCache() throws {
        var window = ResponsesConversationWindow(instructions: "STATIC_INSTRUCTIONS", sessionID: "cache-default")
        XCTAssertNil(window.maxRetainedScreenshots, "Per-turn screenshot pruning must be disabled by default to preserve Azure Prompt Cache prefix")

        let img1 = Data("jpeg-frame-1".utf8)
        let img2 = Data("jpeg-frame-2".utf8)
        let img3 = Data("jpeg-frame-3".utf8)
        let img4 = Data("jpeg-frame-4".utf8)

        window.appendUserMessage(text: "Turn 1", jpegData: img1, imageDetail: .high)
        window.appendAssistantText("Reply 1")
        let prefixAfterTurn1 = try JSONSerialization.data(withJSONObject: window.serializedInput(), options: [.sortedKeys])

        window.appendUserMessage(text: "Turn 2", jpegData: img2, imageDetail: .high)
        window.appendAssistantText("Reply 2")
        window.appendUserMessage(text: "Turn 3", jpegData: img3, imageDetail: .high)
        window.appendAssistantText("Reply 3")
        window.appendScreenAttachment(jpegData: img4, caption: "Turn 4", detail: .high)

        XCTAssertEqual(window.retainedScreenshotCount, 4, "All 4 screenshots must stay intact in default append-only mode")
        XCTAssertEqual(window.prunedScreenshotCount, 0)

        let fullSerialized = window.serializedInput()
        let prefixNow = try JSONSerialization.data(withJSONObject: Array(fullSerialized.prefix(2)), options: [.sortedKeys])
        XCTAssertEqual(prefixAfterTurn1, prefixNow, "Earlier turns must remain byte-for-byte identical so Azure Prompt Cache prefix never invalidates")
    }

    func testConversationWindowClampingHintsAndReset() throws {
        let clampedLow = ResponsesConversationWindow(instructions: "I", maxRetainedScreenshots: 0)
        XCTAssertEqual(clampedLow.maxRetainedScreenshots, 1)
        let clampedHigh = ResponsesConversationWindow(instructions: "I", maxRetainedScreenshots: 99)
        XCTAssertEqual(clampedHigh.maxRetainedScreenshots, ResponsesConversationWindow.maxAllowedRetainedScreenshots)

        var window = ResponsesConversationWindow(instructions: "STATIC", sessionID: "stable-key")
        window.appendUserMessage(text: "First turn")

        let input = window.serializedInput()
        XCTAssertEqual(input.count, 1)
        let firstContent = try XCTUnwrap(input[0]["content"] as? [[String: Any]])
        XCTAssertEqual(firstContent[0]["text"] as? String, "First turn")

        // Preserve cache key by default on reset
        let originalKey = window.promptCacheKey
        window.resetConversation(rotateCacheKey: false)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertEqual(window.promptCacheKey, originalKey)

        // Rotate cache key when requested
        window.resetConversation(rotateCacheKey: true)
        XCTAssertNotEqual(window.promptCacheKey, originalKey)
        XCTAssertTrue(window.promptCacheKey.hasPrefix("skydive-responses-"))
        XCTAssertLessThanOrEqual(window.promptCacheKey.count, 64)
    }

    // MARK: 5. Incremental SSE Parser (Fragmented Chunks & Split Multi-Byte UTF-8)

    func testSSEParserFragmentedUTF8ChineseAndImmediateDeltaEmission() {
        let ssePayload =
            "\u{FEFF}" +
            ": keep-alive\r\n\r\n" +
            "event: response.created\r\n" +
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_001\"}}\r\n\r\n" +
            "event: response.output_text.delta\r\n" +
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"你好，\"}\r\n\r\n" +
            "event: response.output_text.delta\n" +
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"明天10点评审🎯\"}\n\n" +
            "event: response.output_text.done\n" +
            "data: {\"type\":\"response.output_text.done\",\"text\":\"你好，明天10点评审🎯\"}\n\n" +
            "event: response.completed\n" +
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_001\",\"usage\":{\"input_tokens\":1500,\"input_tokens_details\":{\"cached_tokens\":1200},\"output_tokens\":42,\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
            "data: [DONE]\n\n"

        let allBytes = Array(ssePayload.utf8)

        // Feed in 1-byte slices to deliberately split the 3-byte UTF-8 BOM, 3-byte Chinese characters,
        // 4-byte emoji, and \r\n CRLF pairs across chunk boundaries.
        var parser = ResponsesSSEParser()
        var collected: [ResponsesParsedEvent] = []
        var firstDeltaIndexInStream: Int?
        var completedIndexInStream: Int?

        for idx in 0..<allBytes.count {
            let slice = Data([allBytes[idx]])
            let events = parser.feed(slice)
            for ev in events {
                if case .assistantTextDelta = ev, firstDeltaIndexInStream == nil {
                    firstDeltaIndexInStream = idx + 1
                }
                if case .responseCompleted = ev {
                    completedIndexInStream = idx + 1
                }
                collected.append(ev)
            }
        }
        collected.append(contentsOf: parser.finish())

        // Verify immediate emission: first delta emitted long before stream completed
        XCTAssertNotNil(firstDeltaIndexInStream)
        XCTAssertNotNil(completedIndexInStream)
        if let first = firstDeltaIndexInStream, let done = completedIndexInStream {
            XCTAssertLessThan(first, done, "assistantTextDelta must emit immediately upon receiving its SSE frame")
        }

        XCTAssertEqual(collected.count, 6)
        XCTAssertEqual(collected[0], .responseCreated(responseID: "resp_001"))
        XCTAssertEqual(collected[1], .assistantTextDelta("你好，"))
        XCTAssertEqual(collected[2], .assistantTextDelta("明天10点评审🎯"))
        XCTAssertEqual(collected[3], .assistantTextDone("你好，明天10点评审🎯"))
        XCTAssertEqual(collected[5], .streamDone)

        if case .responseCompleted(let usage, let metadata) = collected[4], let usage {
            XCTAssertEqual(usage, ResponsesUsage(
                inputTokens: 1500,
                outputTokens: 42,
                cachedTokens: 1200,
                reasoningTokens: 0
            ))
            XCTAssertEqual(usage.cacheHitRate, 0.8, accuracy: 1e-6)
            XCTAssertEqual(usage.totalTokens, 1542)
            XCTAssertEqual(metadata.outcome, .completed)
            XCTAssertEqual(metadata.responseID, "resp_001")
            XCTAssertEqual(metadata.deltaCount, 2)
            XCTAssertTrue(metadata.usagePresent)
        } else {
            XCTFail("Expected responseCompleted usage and immutable terminal metadata")
        }
    }

    // MARK: 6. SSE Parser Error Frames

    func testSSEParserErrorAndResponseFailedFrames() {
        let sse = """
        event: response.failed
        data: {"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"Upstream timeout"}}}

        event: error
        data: {"type":"error","error":{"code":"rate_limit_exceeded","message":"Too many requests"}}

        event: error
        data: raw unparsed error frame

        """

        var parser = ResponsesSSEParser()
        var events = parser.feed(Data(sse.utf8))
        events.append(contentsOf: parser.finish())

        XCTAssertEqual(events.count, 3)
        if case .error(let msg, let meta) = events[0] {
            XCTAssertEqual(msg, "[server_error] Upstream timeout")
            XCTAssertEqual(meta?.outcome, .failed(message: "[server_error] Upstream timeout"))
        } else {
            XCTFail("Expected .error with failed metadata for response.failed")
        }
        XCTAssertEqual(events[1], .error("[rate_limit_exceeded] Too many requests"))
        XCTAssertEqual(events[2], .error("raw unparsed error frame"))
    }

    // MARK: 7. End-to-End Mocked Streaming Flow & Multi-Turn Cache Continuity

    func testClientEndToEndMockedStreamingFlowAndMultiTurnHistory() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let collector = EventCollector()
        let recorder = RequestRecorder()
        let audioRecorder = AudioSinkRecorder()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_SKYDIVE_WIRE_PROMPT",
            maxRetainedScreenshots: 2,
            sessionID: "e2e01",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            audioSink: { pcm in
                await audioRecorder.append(pcm)
            },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let turnIndex = await recorder.count()
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    let reply = turnIndex == 1 ? "已看到日历" : "已点击明天"
                    let cached = turnIndex == 1 ? 0 : 1100
                    let chunks = [
                        "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"r\(turnIndex)\"}}\n\n",
                        "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(String(reply.prefix(2)))\"}\n\n",
                        "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(String(reply.dropFirst(2)))\"}\n\n",
                        "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"\(reply)\"}\n\n",
                        "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\(turnIndex)\",\"usage\":{\"input_tokens\":1400,\"input_tokens_details\":{\"cached_tokens\":\(cached)},\"output_tokens\":20,\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n",
                        "data: [DONE]\n\n"
                    ]
                    for c in chunks {
                        continuation.yield(Data(c.utf8))
                    }
                    continuation.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        await client.setEventHandler { event in
            Task { await collector.append(event) }
        }

        try await client.connect()
        let isConn = await client.connected()
        XCTAssertTrue(isConn)

        // Verify audio sink forwarding for AzureTranscriptionClient wiring
        let fakePCM = Data([0x01, 0x02, 0x03, 0x04])
        await client.appendAudioPCM16(fakePCM)
        let recordedAudio = await audioRecorder.chunks
        XCTAssertEqual(recordedAudio, [fakePCM])

        // Turn 1: user text + JPEG
        let jpg1 = Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9])
        try await client.sendUserText("看下日历", attachedJPEG: jpg1, triggerResponse: true)

        // Turn 2: screen attachment overload + second user turn
        let jpg2 = Data([0xFF, 0xD8, 0x02, 0xFF, 0xD9])
        try await client.sendScreenAttachment(jpg2, caption: "zoomed view", detail: .low)
        try await client.sendUserText("点明天", attachedJPEG: nil, triggerResponse: true)

        // Yield briefly for eventHandler Task hops to finish
        try await Task.sleep(nanoseconds: 50_000_000)

        let usage = await client.currentUsageSummary()
        XCTAssertEqual(usage.responseCount, 2)
        XCTAssertEqual(usage.inputTokens, 2800)
        XCTAssertEqual(usage.outputTokens, 40)
        XCTAssertEqual(usage.cachedTokens, 1100)
        XCTAssertEqual(usage.reasoningTokens, 0)
        XCTAssertEqual(usage.lastUsage?.cachedTokens, 1100)

        // Inspect both serialized HTTP request bodies
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0]["prompt_cache_key"] as? String, "skydive-responses-e2e01")
        XCTAssertEqual(bodies[1]["prompt_cache_key"] as? String, "skydive-responses-e2e01")
        XCTAssertEqual(bodies[0]["instructions"] as? String, bodies[1]["instructions"] as? String)
        XCTAssertEqual(bodies[0]["store"] as? Bool, true)
        XCTAssertNil(bodies[0]["previous_response_id"])
        XCTAssertEqual(bodies[1]["store"] as? Bool, true)
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "r1")

        let turn2Input = try XCTUnwrap(bodies[1]["input"] as? [[String: Any]])
        // Turn 2 chains via previous_response_id="r1" and sends ONLY the delta:
        // [screen(jpg2, detail=low), user2("点明天")]
        XCTAssertEqual(turn2Input.count, 2)
        let lowDetailParts = try XCTUnwrap(turn2Input[0]["content"] as? [[String: Any]])
        XCTAssertEqual(lowDetailParts[1]["detail"] as? String, "low")

        // Full local conversation window still retains Turn 1 assistant output for fallback recovery.
        let fullWindow = await client.conversationSnapshot().serializedInput()
        XCTAssertEqual(fullWindow[1]["role"] as? String, "assistant")
        let assistantParts = try XCTUnwrap(fullWindow[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistantParts[0]["type"] as? String, "output_text")
        XCTAssertEqual(assistantParts[0]["text"] as? String, "已看到日历")

        // Verify emitted RealtimeEvents include connected, deltas, done, and responseDone
        let events = await collector.events
        var deltas: [String] = []
        var dones: [String] = []
        var responseDoneCount = 0
        var connectedBackend: String?
        for ev in events {
            switch ev {
            case .connected(let backend):
                connectedBackend = backend
            case .assistantTextDelta(let d):
                deltas.append(d)
            case .assistantTextDone(let full):
                dones.append(full)
            case .responseDone:
                responseDoneCount += 1
            case .responseTerminal(let meta) where meta.outcome == .completed:
                responseDoneCount += 1
            case .error(let msg):
                XCTFail("Unexpected error event: \(msg)")
            default:
                break
            }
        }
        XCTAssertEqual(connectedBackend, "Azure Responses (gpt-4.1)")
        XCTAssertEqual(deltas, ["已看", "到日历", "已点", "击明天"])
        XCTAssertEqual(dones, ["已看到日历", "已点击明天"])
        XCTAssertEqual(responseDoneCount, 2)

        await client.disconnect()
        let isStillConnected = await client.connected()
        XCTAssertFalse(isStillConnected)
    }

    // MARK: 8. In-Flight Cancellation

    func testCancelResponseAbortsInFlightStreamCleanly() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let collector = EventCollector()
        let probe = CancellationProbe()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            streamExecutorOverride: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.onTermination = { _ in
                        Task { await probe.markTerminated() }
                    }
                    continuation.yield(Data(
                        "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"r_slow\"}}\n\n".utf8
                    ))
                    continuation.yield(Data(
                        "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"半截输出\"}\n\n".utf8
                    ))
                    // Intentionally keep stream open until cancelled
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        await client.setEventHandler { event in
            Task { await collector.append(event) }
        }

        let inFlight = Task {
            try await client.sendUserText("慢速长任务", attachedJPEG: nil, triggerResponse: true)
        }

        await collector.waitForFirstDelta()
        await client.cancelResponse()
        await probe.waitForTermination()

        // In-flight task must finish cleanly without throwing or hanging
        try await inFlight.value

        try await Task.sleep(nanoseconds: 40_000_000)

        let terminated = await probe.didTerminate
        XCTAssertTrue(terminated, "cancelResponse() must abort the underlying streaming task")

        let events = await collector.events
        for ev in events {
            if ev.responseTerminalMetadata != nil {
                XCTFail("Cancelled response must not emit terminal event")
            }
            if case .error(let msg) = ev {
                XCTFail("Cancelled response must not emit spurious .error(\(msg))")
            }
        }

        // Cancelled in-flight turn (unsynced user prompt + any partial reply) must be rolled back cleanly
        let snapshot = await client.conversationSnapshot()
        XCTAssertEqual(snapshot.items.count, 0, "Aborted in-flight user prompt and partial reply must both be rolled back")
    }

    // MARK: 9. HTTP Error & Function Call Tool Output Round-Trip

    func testHTTPErrorEmitsErrorEventAndThrows() async {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let collector = EventCollector()

        let client = ResponsesClient(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            streamExecutorOverride: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(Data(
                        "{\"error\":{\"code\":\"unsupported_value\",\"message\":\"Unsupported reasoning effort\"}}".utf8
                    ))
                    continuation.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 400, chunks: stream)
            }
        )

        await client.setEventHandler { event in
            Task { await collector.append(event) }
        }

        do {
            try await client.sendUserText("test", attachedJPEG: nil, triggerResponse: true)
            XCTFail("Expected ResponsesError.httpError")
        } catch let err as ResponsesError {
            guard case .httpError(let status, let message) = err else {
                XCTFail("Expected httpError, got \(err)")
                return
            }
            XCTAssertEqual(status, 400)
            XCTAssertTrue(message.contains("Unsupported reasoning effort"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        let events = await collector.events
        let sawError = events.contains {
            if case .error(let msg) = $0 { return msg.contains("400") }
            return false
        }
        XCTAssertTrue(sawError, "HTTP 400 must surface .error event to handler")
    }

    // MARK: - Prewarm Connection (Cold Start, Throttle, Idle Re-run, Concurrent Dedup)

    func testPrewarmConnectionColdStartThrottleIdleReRunAndConcurrentDedup() async throws {
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: CFAbsoluteTime
            init(_ initial: CFAbsoluteTime) { self.current = initial }
            func now() -> CFAbsoluteTime {
                lock.lock(); defer { lock.unlock() }
                return current
            }
            func advance(by seconds: TimeInterval) {
                lock.lock(); defer { lock.unlock() }
                current += seconds
            }
        }

        actor PrewarmProbe {
            private(set) var requests: [URLRequest] = []
            private var delayNanoseconds: UInt64 = 0

            func setDelay(nanoseconds: UInt64) {
                delayNanoseconds = nanoseconds
            }

            func handle(_ request: URLRequest) async throws -> Int {
                requests.append(request)
                let delay = delayNanoseconds
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                // Azure /openai/v1/responses returns 405 Method Not Allowed on HEAD — proves socket warm.
                return 405
            }

            func count() -> Int { requests.count }
            func lastRequest() -> URLRequest? { requests.last }
        }

        let clock = FakeClock(1_000.0)
        let probe = PrewarmProbe()
        let authCounter = RequestRecorder()
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])

        let client = ResponsesClient(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: {
                // Track auth header warmups alongside HEAD requests.
                var marker = URLRequest(url: URL(string: "https://auth.local")!)
                marker.httpMethod = "AUTH"
                await authCounter.record(marker)
                return ["api-key": "mock-key"]
            },
            streamExecutorOverride: { _ in
                let sse = """
                event: response.created
                data: {"type":"response.created","response":{"id":"r_warm"}}

                event: response.output_text.done
                data: {"type":"response.output_text.done","text":"ok"}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"r_warm","usage":{"input_tokens":10,"output_tokens":2}}}

                """
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            },
            prewarmHandlerOverride: { request in
                try await probe.handle(request)
            },
            nowProvider: { clock.now() }
        )

        // 1. Cold start executes HEAD + auth warmup on exact responsesURL with 5s timeout.
        await client.prewarmConnection(maxIdleSeconds: 45)
        let count1 = await probe.count()
        XCTAssertEqual(count1, 1)
        let maybeFirstReq = await probe.lastRequest()
        let firstReq = try XCTUnwrap(maybeFirstReq)
        XCTAssertEqual(firstReq.httpMethod, "HEAD")
        XCTAssertEqual(firstReq.url?.absoluteString, "https://example-resource.openai.azure.com/openai/v1/responses")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "api-key"), "mock-key")
        XCTAssertEqual(firstReq.timeoutInterval, 5, accuracy: 0.01)

        // 2. Within maxIdleSeconds (30s < 45s): throttled (no extra HEAD).
        clock.advance(by: 30)
        await client.prewarmConnection(maxIdleSeconds: 45)
        let count2 = await probe.count()
        XCTAssertEqual(count2, 1, "Prewarm within maxIdleSeconds must be throttled")

        // 3. Past maxIdleSeconds (total 50s >= 45s): re-runs HEAD.
        clock.advance(by: 20)
        await client.prewarmConnection(maxIdleSeconds: 45)
        let count3 = await probe.count()
        XCTAssertEqual(count3, 2, "Prewarm after idle threshold must re-run")

        // 4. Real request refreshes lastConnectionActivityAt so subsequent prewarm within 45s is skipped.
        clock.advance(by: 40)
        try await client.sendUserText("ping", attachedJPEG: nil, triggerResponse: true)
        clock.advance(by: 20) // only 20s since real request (< 45s)
        await client.prewarmConnection(maxIdleSeconds: 45)
        let count4 = await probe.count()
        XCTAssertEqual(count4, 2, "Real streaming request must refresh lastConnectionActivityAt")

        // 5. Concurrent calls past idle threshold deduplicate to exactly ONE HEAD call.
        clock.advance(by: 50)
        await probe.setDelay(nanoseconds: 60_000_000)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await client.prewarmConnection(maxIdleSeconds: 45)
                }
            }
        }
        let count5 = await probe.count()
        XCTAssertEqual(count5, 3, "Concurrent prewarmConnection calls must deduplicate into a single in-flight HEAD")
        let execCount = await client.prewarmExecutionCount()
        XCTAssertEqual(execCount, 3)
    }

    // MARK: - Previous Response ID Incremental Chaining & Fallback

    func testPreviousResponseIDIncrementalChainingResetAndIncompleteInvalidation() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let recorder = RequestRecorder()

        let client = ResponsesClient(
            config: cfg,
            instructions: "SYSTEM_V1",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let idx = await recorder.count()
                let sse: String
                switch idx {
                case 1:
                    sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_1"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"click 100 100"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_1","status":"completed","usage":{"input_tokens":800,"output_tokens":12}}}

                    """
                case 2:
                    sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_2"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"done"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_2","status":"completed","usage":{"input_tokens":850,"output_tokens":8}}}

                    """
                case 3:
                    // Incomplete turn must invalidate previous_response_id chaining
                    sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_3_inc"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"partial"}

                    event: response.incomplete
                    data: {"type":"response.incomplete","response":{"id":"resp_turn_3_inc","status":"incomplete","usage":{"input_tokens":900,"output_tokens":5}}}

                    """
                default:
                    sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_\(idx)"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"ok_\(idx)"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_\(idx)","status":"completed","usage":{"input_tokens":950,"output_tokens":6}}}

                    """
                }
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        let shot1 = Data([0xFF, 0xD8, 0x01, 0x01, 0xFF, 0xD9])
        let shot2 = Data([0xFF, 0xD8, 0x02, 0x02, 0xFF, 0xD9])
        let shot3 = Data([0xFF, 0xD8, 0x03, 0x03, 0xFF, 0xD9])

        // Turn 1: full send, no previous_response_id
        try await client.sendUserText("第一步", attachedJPEG: shot1, triggerResponse: true)
        let rid1 = await client.currentServerResponseID()
        let synced1 = await client.currentSyncedItemCount()
        XCTAssertEqual(rid1, "resp_turn_1")
        XCTAssertEqual(synced1, 2, "Turn 1 user + assistant items should be marked synced")

        // Turn 2: chained delta-only send referencing resp_turn_1
        try await client.sendUserText("第二步", attachedJPEG: shot2, triggerResponse: true)
        let rid2 = await client.currentServerResponseID()
        let synced2 = await client.currentSyncedItemCount()
        XCTAssertEqual(rid2, "resp_turn_2")
        XCTAssertEqual(synced2, 4)

        // Turn 3: incomplete response invalidates chaining
        try await client.sendUserText("第三步", attachedJPEG: shot3, triggerResponse: true)
        let rid3 = await client.currentServerResponseID()
        let synced3 = await client.currentSyncedItemCount()
        XCTAssertNil(rid3, "response.incomplete must invalidate lastServerResponseID")
        XCTAssertEqual(synced3, 0, "response.incomplete must reset syncedItemCount")

        // Turn 4: after incomplete turn, client must send full window without previous_response_id
        try await client.sendUserText("第四步", attachedJPEG: nil, triggerResponse: true)
        let rid4 = await client.currentServerResponseID()
        XCTAssertEqual(rid4, "resp_turn_4")

        // setInstructions must invalidate chain; next turn sends full window
        await client.setInstructions("SYSTEM_V2")
        let ridAfterInstr = await client.currentServerResponseID()
        XCTAssertNil(ridAfterInstr)
        try await client.sendUserText("第五步", attachedJPEG: nil, triggerResponse: true)

        // resetConversation must invalidate chain and clear window
        await client.resetConversation()
        let ridAfterReset = await client.currentServerResponseID()
        let syncedAfterReset = await client.currentSyncedItemCount()
        XCTAssertNil(ridAfterReset)
        XCTAssertEqual(syncedAfterReset, 0)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 5)

        // Body 0 (Turn 1): store=true, no previous_response_id, contains shot1
        XCTAssertEqual(bodies[0]["store"] as? Bool, true)
        XCTAssertNil(bodies[0]["previous_response_id"])
        let input0 = try XCTUnwrap(bodies[0]["input"] as? [[String: Any]])
        XCTAssertEqual(input0.count, 1, "Turn 1 should include user item")

        // Body 1 (Turn 2): chained via resp_turn_1, contains ONLY Turn 2 user delta (shot2)
        XCTAssertEqual(bodies[1]["store"] as? Bool, true)
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_turn_1")
        let input1 = try XCTUnwrap(bodies[1]["input"] as? [[String: Any]])
        XCTAssertEqual(input1.count, 1, "Turn 2 delta should contain only Turn 2 user message")
        XCTAssertEqual(input1[0]["role"] as? String, "user")
        let input1Content = try XCTUnwrap(input1[0]["content"] as? [[String: Any]])
        let input1ImageURL = try XCTUnwrap(input1Content.first(where: { ($0["type"] as? String) == "input_image" })?["image_url"] as? String)
        XCTAssertTrue(input1ImageURL.contains(shot2.base64EncodedString()), "Turn 2 delta must include shot2")
        XCTAssertFalse(input1ImageURL.contains(shot1.base64EncodedString()), "Turn 2 delta must NOT re-upload Turn 1 shot1")
        let input1Str = String(data: try JSONSerialization.data(withJSONObject: input1, options: [.withoutEscapingSlashes]), encoding: .utf8) ?? ""
        XCTAssertFalse(input1Str.contains(shot1.base64EncodedString()), "Turn 2 delta must NOT re-upload Turn 1 shot1 anywhere")
        XCTAssertFalse(input1Str.contains("click 100 100"), "Turn 2 delta must NOT duplicate Turn 1 assistant output")

        // Body 3 (Turn 4 after incomplete Turn 3): full window, no previous_response_id
        XCTAssertNil(bodies[3]["previous_response_id"])
        let input3 = try XCTUnwrap(bodies[3]["input"] as? [[String: Any]])
        XCTAssertGreaterThan(input3.count, 4, "Turn 4 after incomplete must resend full conversation window")

        // Body 4 (Turn 5 after setInstructions): full window, no previous_response_id
        XCTAssertNil(bodies[4]["previous_response_id"])
        XCTAssertEqual(bodies[4]["instructions"] as? String, "SYSTEM_V2")
        let input4 = try XCTUnwrap(bodies[4]["input"] as? [[String: Any]])
        XCTAssertGreaterThan(input4.count, 6, "Turn 5 after setInstructions must resend full conversation window")
    }

    func testPreviousResponseIDFallbackOn400And404RetriesFullWindowOnce() async throws {
        for statusCode in [400, 404] {
            let cfg = EnvConfig(values: [
                "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
                "AZURE_OPENAI_API_KEY": "mock-key"
            ])
            let recorder = RequestRecorder()
            let events = EventCollector()

            let client = ResponsesClient(
                config: cfg,
                instructions: "SYSTEM_FALLBACK",
                telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
                headersProviderOverride: { ["api-key": "mock-key"] },
                streamExecutorOverride: { request in
                    await recorder.record(request)
                    let idx = await recorder.count()
                    if idx == 1 {
                        let sse = """
                        event: response.created
                        data: {"type":"response.created","response":{"id":"resp_expired_\(statusCode)"}}

                        event: response.output_text.done
                        data: {"type":"response.output_text.done","text":"turn1_reply"}

                        event: response.completed
                        data: {"type":"response.completed","response":{"id":"resp_expired_\(statusCode)","usage":{"input_tokens":400,"output_tokens":10}}}

                        """
                        let stream = AsyncThrowingStream<Data, Error> { cont in
                            cont.yield(Data(sse.utf8))
                            cont.finish()
                        }
                        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                    } else if idx == 2 {
                        // Reject chained Turn 2 with HTTP 400 or 404 referencing previous_response_id
                        let errBody = statusCode == 400
                            ? #"{"error":{"message":"Invalid previous_response_id: resp_expired_400"}}"#
                            : #"{"error":{"message":"Previous response resp_expired_404 not found"}}"#
                        let stream = AsyncThrowingStream<Data, Error> { cont in
                            cont.yield(Data(errBody.utf8))
                            cont.finish()
                        }
                        return ResponsesHTTPStreamResponse(statusCode: statusCode, chunks: stream)
                    } else {
                        // Retry succeeds with full window and fresh response ID
                        let sse = """
                        event: response.created
                        data: {"type":"response.created","response":{"id":"resp_recovered_\(statusCode)"}}

                        event: response.output_text.done
                        data: {"type":"response.output_text.done","text":"recovered_reply"}

                        event: response.completed
                        data: {"type":"response.completed","response":{"id":"resp_recovered_\(statusCode)","usage":{"input_tokens":700,"output_tokens":12}}}

                        """
                        let stream = AsyncThrowingStream<Data, Error> { cont in
                            cont.yield(Data(sse.utf8))
                            cont.finish()
                        }
                        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                    }
                }
            )

            await client.setEventHandler { ev in
                Task { await events.append(ev) }
            }

            let shot1 = Data([0xFF, 0xD8, 0x0A, 0xFF, 0xD9])
            try await client.sendUserText("first turn", attachedJPEG: shot1, triggerResponse: true)
            try await client.sendUserText("second turn", attachedJPEG: nil, triggerResponse: true)

            let bodies = try await recorder.decodedBodies()
            XCTAssertEqual(bodies.count, 3, "HTTP \(statusCode) fallback must make 3 total requests: Turn 1, failed chained Turn 2, full-window retry")

            // Request 2 (attempted chained delta) had previous_response_id
            XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_expired_\(statusCode)")
            let deltaInput = try XCTUnwrap(bodies[1]["input"] as? [[String: Any]])
            XCTAssertEqual(deltaInput.count, 1)

            // Request 3 (1-shot fallback) omitted previous_response_id and sent the full window (user1 + assistant1 + user2)
            XCTAssertNil(bodies[2]["previous_response_id"])
            let fallbackInput = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
            XCTAssertEqual(fallbackInput.count, 3, "Fallback retry must send full conversation window")
            let fallbackJSON = String(data: try JSONSerialization.data(withJSONObject: fallbackInput, options: [.withoutEscapingSlashes]), encoding: .utf8) ?? ""
            XCTAssertTrue(fallbackJSON.contains(shot1.base64EncodedString()))
            XCTAssertTrue(fallbackJSON.contains("turn1_reply"))
            XCTAssertTrue(fallbackJSON.contains("second turn"))

            try await Task.sleep(nanoseconds: 20_000_000)
            let recordedEvents = await events.events
            let errors = recordedEvents.compactMap { ev -> String? in
                if case .error(let msg) = ev { return msg }
                return nil
            }
            XCTAssertTrue(errors.isEmpty, "Recovered 1-shot fallback for HTTP \(statusCode) must NOT surface an error event")
            let recoveredID = await client.currentServerResponseID()
            XCTAssertEqual(recoveredID, "resp_recovered_\(statusCode)")
        }
    }

    func testCancelInFlightTurn2PreservesTurn1ServerChainAndRollsBackIncompleteOutput() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let recorder = RequestRecorder()
        let collector = EventCollector()
        let probe = CancellationProbe()

        let client = ResponsesClient(
            config: cfg,
            instructions: "SYSTEM_STEER",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let idx = await recorder.count()
                switch idx {
                case 1:
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_1"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"click 100 100"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_1","status":"completed","usage":{"input_tokens":500,"output_tokens":10}}}

                    """
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                case 2:
                    // Turn 2 emits a partial text delta + completed text item, then stalls until cancelled mid-flight.
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.onTermination = { _ in
                            Task { await probe.markTerminated() }
                        }
                        let partialSSE = """
                        event: response.created
                        data: {"type":"response.created","response":{"id":"resp_turn_2_aborted"}}

                        event: response.output_text.delta
                        data: {"type":"response.output_text.delta","delta":"partial_aborted"}

                        event: response.output_text.done
                        data: {"type":"response.output_text.done","text":"partial_aborted_output"}

                        """
                        cont.yield(Data(partialSSE.utf8))
                        // Keep stream open until cancelled
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                case 3:
                    // Turn 3 (steering) chains onto resp_turn_1 cleanly
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_3_steered"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"say 好的，已调整\\ndone"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_3_steered","status":"completed","usage":{"input_tokens":620,"output_tokens":15}}}

                    """
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                case 4:
                    // Turn 4 simulates expired chain (HTTP 404) to verify fallback still works after cancellation recovery
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(#"{"error":{"message":"Previous response resp_turn_3_steered not found"}}"#.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 404, chunks: stream)
                default:
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_turn_4_recovered"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"recovered_after_404"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_turn_4_recovered","status":"completed","usage":{"input_tokens":800,"output_tokens":10}}}

                    """
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                }
            }
        )

        await client.setEventHandler { ev in
            Task { await collector.append(ev) }
        }

        // Turn 1 succeeds and establishes chain at resp_turn_1
        let shot1 = Data([0xFF, 0xD8, 0x11, 0xFF, 0xD9])
        try await client.sendUserText("发消息给 Ethan", attachedJPEG: shot1, triggerResponse: true)
        let ridAfterT1 = await client.currentServerResponseID()
        let syncedAfterT1 = await client.currentSyncedItemCount()
        XCTAssertEqual(ridAfterT1, "resp_turn_1")
        XCTAssertEqual(syncedAfterT1, 2)

        // Start Turn 2 and cancel mid-flight after it yields partial assistant output
        let turn2Task = Task {
            try await client.sendUserText("继续第二步", attachedJPEG: nil, triggerResponse: true)
        }
        await collector.waitForFirstDelta()
        // Brief yield so output_text.done is processed before cancellation
        try await Task.sleep(nanoseconds: 30_000_000)
        await client.cancelResponse()
        await probe.waitForTermination()
        try await turn2Task.value

        // Server chain must STILL point to resp_turn_1, and aborted Turn 2 unsynced user + assistant items must be rolled back
        let ridAfterCancel = await client.currentServerResponseID()
        let syncedAfterCancel = await client.currentSyncedItemCount()
        XCTAssertEqual(ridAfterCancel, "resp_turn_1", "Cancelling in-flight Turn 2 must preserve Turn 1 lastServerResponseID")
        XCTAssertEqual(syncedAfterCancel, 2, "Cancelling in-flight Turn 2 must preserve Turn 1 syncedItemCount")
        let windowAfterCancel = await client.conversationSnapshot().serializedInput()
        let windowJSON = String(data: try JSONSerialization.data(withJSONObject: windowAfterCancel), encoding: .utf8) ?? ""
        XCTAssertFalse(windowJSON.contains("partial_aborted_output"), "Aborted Turn 2 assistant output must be rolled back from conversationWindow")
        XCTAssertFalse(windowJSON.contains("继续第二步"), "Aborted Turn 2 unsynced user turn must be rolled back from conversationWindow")
        XCTAssertEqual(windowAfterCancel.count, 2, "Window should retain Turn 1 user and Turn 1 assistant only")

        // Turn 3 (mid-execution steering) chains cleanly onto resp_turn_1 with delta-only input
        let shot3 = Data([0xFF, 0xD8, 0x33, 0xFF, 0xD9])
        try await client.sendUserText("改成发给 Alice", attachedJPEG: shot3, triggerResponse: true)

        // Turn 4 verifies 404 fallback still retries full window cleanly
        try await client.sendUserText("再确认一下", attachedJPEG: nil, triggerResponse: true)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 5)
        XCTAssertEqual(bodies[2]["previous_response_id"] as? String, "resp_turn_1", "Turn 3 must chain onto Turn 1 after Turn 2 cancellation")
        let turn3Input = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
        let turn3JSON = String(data: try JSONSerialization.data(withJSONObject: turn3Input, options: [.withoutEscapingSlashes]), encoding: .utf8) ?? ""
        XCTAssertTrue(turn3JSON.contains("改成发给 Alice"))
        XCTAssertTrue(turn3JSON.contains(shot3.base64EncodedString()))
        XCTAssertFalse(turn3JSON.contains(shot1.base64EncodedString()), "Chained Turn 3 delta must NOT re-send Turn 1 screenshot")
        XCTAssertFalse(turn3JSON.contains("partial_aborted_output"), "Chained Turn 3 delta must NOT include rolled-back Turn 2 output")

        // Turn 4 fallback retry omitted previous_response_id and recovered
        XCTAssertNil(bodies[4]["previous_response_id"])
        let finalRID = await client.currentServerResponseID()
        XCTAssertEqual(finalRID, "resp_turn_4_recovered")
    }

    func testMultiImageUserTurnSerializationAndCustomPruneMarkers() async throws {
        var window = ResponsesConversationWindow(
            instructions: "STATIC_MULTI",
            sessionID: "multi01",
            maxRetainedScreenshots: 2
        )

        let img1 = Data("batch-img-1".utf8)
        let img2 = Data("batch-img-2".utf8)
        let img3 = Data("batch-img-3".utf8)

        window.appendUserMessage(
            text: "[WIRE_RESULTS]\n1. [OK] click 0.2 0.3",
            images: [
                ScreenImageAttachment(
                    jpegData: img1,
                    caption: "[Step 1 screenshot after: click 0.2 0.3]",
                    pruneMarker: "[screenshot #1 pruned — use recall_screen #1]"
                ),
                ScreenImageAttachment(
                    jpegData: img2,
                    caption: "[Step 2 screenshot after: click 0.5 0.3]",
                    pruneMarker: "[screenshot #2 pruned — use recall_screen #2]"
                ),
                ScreenImageAttachment(
                    jpegData: img3,
                    caption: "[Step 3 screenshot after: click 0.8 0.3]",
                    pruneMarker: "[screenshot #3 pruned — use recall_screen #3]"
                )
            ],
            imageDetail: .auto
        )

        let serialized = window.serializedInput()
        XCTAssertEqual(serialized.count, 1, "Multiple batch screenshots must be packed into ONE user message")
        XCTAssertEqual(serialized[0]["role"] as? String, "user")

        let content = try XCTUnwrap(serialized[0]["content"] as? [[String: Any]])
        // 1 leading text + 3*(caption + image/pruned-marker) = 7 parts
        XCTAssertEqual(content.count, 7)
        XCTAssertEqual(content[0]["type"] as? String, "input_text")
        XCTAssertEqual(content[1]["text"] as? String, "[Step 1 screenshot after: click 0.2 0.3]")
        // img1 exceeded maxRetainedScreenshots=2 so it must be replaced by its custom pruneMarker
        XCTAssertEqual(content[2]["type"] as? String, "input_text")
        XCTAssertEqual(content[2]["text"] as? String, "[screenshot #1 pruned — use recall_screen #1]")
        // img2 and img3 retained as paired caption + input_image
        XCTAssertEqual(content[3]["text"] as? String, "[Step 2 screenshot after: click 0.5 0.3]")
        XCTAssertEqual(content[4]["type"] as? String, "input_image")
        XCTAssertEqual(content[4]["image_url"] as? String, "data:image/jpeg;base64,\(img2.base64EncodedString())")
        XCTAssertEqual(content[5]["text"] as? String, "[Step 3 screenshot after: click 0.8 0.3]")
        XCTAssertEqual(content[6]["type"] as? String, "input_image")
        XCTAssertEqual(content[6]["image_url"] as? String, "data:image/jpeg;base64,\(img3.base64EncodedString())")

        // Verify sendUserText(_:attachedImages:) on ResponsesClient emits the exact multi-image payload
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let client = ResponsesClient(
            config: cfg,
            instructions: "MULTI_WIRE",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false)
        )
        try await client.sendUserText(
            "[WIRE_RESULTS]\nbatch",
            attachedImages: [
                ScreenImageAttachment(jpegData: img1, caption: "[Step 1 screenshot after: click 0.1 0.2]"),
                ScreenImageAttachment(jpegData: img2, caption: "[Step 2 screenshot after: click 0.4 0.5]")
            ],
            triggerResponse: false
        )
        let payload = try await client.buildRequestPayload()
        let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        let parts = try XCTUnwrap(input[0]["content"] as? [[String: Any]])
        let imageParts = parts.filter { ($0["type"] as? String) == "input_image" }
        XCTAssertEqual(imageParts.count, 2)
    }

    func testTransientStaleConnectionErrorRetriesOnceBeforeFirstDeltaAndSucceeds() async throws {
        actor AttemptCounter {
            var attempts = 0
            func next() -> Int {
                attempts += 1
                return attempts
            }
            func count() -> Int { attempts }
        }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let counter = AttemptCounter()
        let collector = EventCollector()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                let attempt = await counter.next()
                if attempt == 1 {
                    throw URLError(.networkConnectionLost)
                }
                let sse =
                    "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_retry_ok\"}}\n\n" +
                    "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"say 重连成功\\n\"}\n\n" +
                    "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"say 重连成功\\n\"}\n\n" +
                    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_retry_ok\",\"status\":\"completed\"}}\n\n" +
                    "data: [DONE]\n\n"
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        await client.setEventHandler { event in
            Task { await collector.append(event) }
        }
        try await client.connect()
        try await client.sendUserText("你好", attachedJPEG: nil, triggerResponse: true)

        let totalAttempts = await counter.count()
        XCTAssertEqual(totalAttempts, 2, "Must transparently retry once on transient URLError(.networkConnectionLost)")
        let serverRID = await client.currentServerResponseID()
        XCTAssertEqual(serverRID, "resp_retry_ok")

        // Verify classifier recognizes transient errors and rejects cancellation/non-transient errors
        XCTAssertTrue(ResponsesClient.isTransientTransportError(URLError(.networkConnectionLost)))
        XCTAssertTrue(ResponsesClient.isTransientTransportError(URLError(.cannotConnectToHost)))
        XCTAssertTrue(ResponsesClient.isTransientTransportError(URLError(.timedOut)))
        XCTAssertTrue(ResponsesClient.isTransientTransportError(NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))))
        XCTAssertFalse(ResponsesClient.isTransientTransportError(URLError(.cancelled)))
        XCTAssertFalse(ResponsesClient.isTransientTransportError(CancellationError()))
    }

    func testTransientErrorAfterFirstDeltaDoesNotRetryAndDuplicateOutput() async throws {
        actor AttemptCounter {
            var attempts = 0
            func next() -> Int {
                attempts += 1
                return attempts
            }
            func count() -> Int { attempts }
        }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let counter = AttemptCounter()
        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                _ = await counter.next()
                let deltaChunk = "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"click 100 100\\n\"}\n\n"
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(deltaChunk.utf8))
                    cont.finish(throwing: URLError(.networkConnectionLost))
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        try await client.connect()
        do {
            try await client.sendUserText("你好", attachedJPEG: nil, triggerResponse: true)
            XCTFail("Expected mid-stream URLError(.networkConnectionLost) to throw without retrying after first delta")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .networkConnectionLost)
        }
        let totalAttempts = await counter.count()
        XCTAssertEqual(totalAttempts, 1, "Must NEVER retry once any SSE delta has already been emitted")
    }
}
