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

    func attach(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
        for chunk in bufferedChunks {
            continuation.yield(chunk)
        }
        bufferedChunks.removeAll()
        if finished {
            continuation.finish()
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
        try? await Task.sleep(nanoseconds: 50_000_000)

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
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: client,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.example.app", pid: 107) },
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
        try? await Task.sleep(nanoseconds: 40_000_000)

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
        try? await Task.sleep(nanoseconds: 50_000_000)

        session.dispatchEventForTesting(.userTranscript("帮我查一下", isFinal: true), telemetryUtteranceID: "u_spec_pre_filt")
        try? await Task.sleep(nanoseconds: 100_000_000)

        let reqCountAfter8C = await recorder.count()
        XCTAssertEqual(
            reqCountAfter8C,
            reqCountBefore8C + 1,
            "Pre-promotion content_filter with unchanged context must NOT auto-replay a duplicate fallback request"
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
}
