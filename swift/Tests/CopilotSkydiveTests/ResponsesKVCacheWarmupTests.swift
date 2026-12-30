import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Test Doubles

private final class WarmupFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: CFAbsoluteTime

    init(_ initial: CFAbsoluteTime = 1_000.0) {
        self.current = initial
    }

    func now() -> CFAbsoluteTime {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current += seconds
    }
}

private actor WarmupRequestProbe {
    private(set) var requests: [URLRequest] = []
    private var delayNanoseconds: UInt64 = 0
    private var nextStatusCode: Int = 200
    private var nextResponseData: Data = WarmupRequestProbe.makeSuccessJSON()
    private var nextError: Error?
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var cancelledCount: Int = 0

    static func makeSuccessJSON(
        responseID: String = "resp_warmup_001",
        inputTokens: Int = 3_420,
        cachedTokens: Int = 0,
        outputTokens: Int = 1
    ) -> Data {
        let obj: [String: Any] = [
            "id": responseID,
            "status": "completed",
            "output": [
                [
                    "type": "message",
                    "role": "assistant",
                    "content": [
                        ["type": "output_text", "text": "ok"]
                    ]
                ]
            ],
            "usage": [
                "input_tokens": inputTokens,
                "output_tokens": outputTokens,
                "input_tokens_details": ["cached_tokens": cachedTokens],
                "output_tokens_details": ["reasoning_tokens": 0]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    func configure(
        statusCode: Int = 200,
        responseData: Data? = nil,
        error: Error? = nil,
        delayNanoseconds: UInt64 = 0
    ) {
        self.nextStatusCode = statusCode
        if let responseData {
            self.nextResponseData = responseData
        }
        self.nextError = error
        self.delayNanoseconds = delayNanoseconds
    }

    func waitForStart(expectedCount: Int = 1) async {
        if requests.count >= expectedCount { return }
        await withCheckedContinuation { cont in
            startedWaiter = cont
        }
    }

    func handle(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        requests.append(request)
        if let waiter = startedWaiter {
            startedWaiter = nil
            waiter.resume()
        }
        let delay = delayNanoseconds
        let status = nextStatusCode
        let data = nextResponseData
        let error = nextError
        if delay > 0 {
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                cancelledCount += 1
                throw error
            }
        }
        if Task.isCancelled {
            cancelledCount += 1
            throw CancellationError()
        }
        if let error {
            throw error
        }
        return (data, status)
    }

    func count() -> Int { requests.count }
    func totalCancelled() -> Int { cancelledCount }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { req in
            let body = try XCTUnwrap(req.httpBody)
            let json = try JSONSerialization.jsonObject(with: body, options: [])
            return try XCTUnwrap(json as? [String: Any])
        }
    }
}

private actor WarmupEventRecorder {
    private(set) var events: [RealtimeEvent] = []

    func append(_ event: RealtimeEvent) {
        events.append(event)
    }

    func snapshot() -> [RealtimeEvent] {
        events
    }
}

private actor WarmupMockTranscriptionTransport: AzureTranscriptionTransport {
    private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    private var isConnected = false
    private(set) var connectCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        eventHandler = handler
    }

    func connect() async throws {
        connectCount += 1
        isConnected = true
        eventHandler?(.connected(model: "azure-streaming-asr"))
    }

    func disconnect() async {
        isConnected = false
    }

    func connected() async -> Bool {
        isConnected
    }

    func appendAudioPCM16(_ pcmData: Data) async {}
    func commitAudioBuffer() async throws {}
    func clearAudioBuffer() async throws {}
}

// MARK: - ResponsesKVCacheWarmupTests

final class ResponsesKVCacheWarmupTests: XCTestCase {

    private func makeTelemetryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("responses-kv-warmup-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(from url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    private func makeRealTurnSSEResponse(responseID: String, text: String = "ok\nstop\n") -> ResponsesHTTPStreamResponse {
        let sse =
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}\n\n" +
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(text.replacingOccurrences(of: "\n", with: "\\n"))\"}\n\n" +
            "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"\(text.replacingOccurrences(of: "\n", with: "\\n"))\"}\n\n" +
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":3500,\"output_tokens\":4,\"input_tokens_details\":{\"cached_tokens\":3400},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n" +
            "data: [DONE]\n\n"
        let stream = AsyncThrowingStream<Data, Error> { cont in
            cont.yield(Data(sse.utf8))
            cont.finish()
        }
        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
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

    // MARK: - 1. Exact Tier-1 Prefix Payload Contract & Telemetry

    func testKVWarmupPayloadMatchesRealTurnTier1PrefixWithStoreFalseStreamFalseMaxTokens16AndZeroImages() async throws {
        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-azure-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let clock = WarmupFakeClock(5_000.0)

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .low,
            sessionID: "kv-contract-01",
            telemetry: telemetry,
            memorySnapshot: "- Prefer concise replies.",
            kvWarmupExecutorOverride: { req in
                clock.advance(by: 0.42)
                return try await probe.handle(req)
            },
            nowProvider: { clock.now() }
        )

        // Sync realistic non-1.0 ptScale display geometry (1280x720 picture -> 2560x1440 screen, ppp = 2.0).
        _ = await client.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )

        let realPayload = try await client.buildRequestPayload()
        await client.prewarmKVCache()
        telemetry.flush()

        let requestCount = await probe.count()
        XCTAssertEqual(requestCount, 1)

        let recordedRequests = await probe.requests
        let req = try XCTUnwrap(recordedRequests.first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(
            req.url?.absoluteString,
            "https://example-resource.openai.azure.com/openai/v1/responses"
        )
        XCTAssertEqual(req.value(forHTTPHeaderField: "api-key"), "test-azure-key")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")

        let decodedBodies = try await probe.decodedBodies()
        let warmupPayload = try XCTUnwrap(decodedBodies.first)
        XCTAssertEqual(warmupPayload["model"] as? String, realPayload["model"] as? String)
        XCTAssertEqual(warmupPayload["instructions"] as? String, realPayload["instructions"] as? String)
        XCTAssertEqual(warmupPayload["prompt_cache_key"] as? String, realPayload["prompt_cache_key"] as? String)

        let warmupReasoning = try XCTUnwrap(warmupPayload["reasoning"] as? [String: Any])
        let realReasoning = try XCTUnwrap(realPayload["reasoning"] as? [String: Any])
        XCTAssertEqual(warmupReasoning["effort"] as? String, realReasoning["effort"] as? String)
        XCTAssertEqual(warmupReasoning["effort"] as? String, "low")

        XCTAssertEqual(warmupPayload["store"] as? Bool, false)
        XCTAssertEqual(warmupPayload["stream"] as? Bool, false)
        XCTAssertEqual(warmupPayload["max_output_tokens"] as? Int, 16)
        XCTAssertNil(warmupPayload["previous_response_id"])

        // Verify frozen memory snapshot is present and Tier-1 stays geometry-invariant across syncPictureGeometry.
        let warmedInstructions = try XCTUnwrap(warmupPayload["instructions"] as? String)
        XCTAssertFalse(warmedInstructions.contains("1280x720"), "Dynamic picture dimensions must not be baked into Tier-1")
        XCTAssertTrue(warmedInstructions.contains("Prefer concise replies."))

        // Verify minimal text-only probe with ZERO screenshots.
        let input = try XCTUnwrap(warmupPayload["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["role"] as? String, "user")
        let content = try XCTUnwrap(input[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"] as? String, "input_text")
        XCTAssertFalse(((content[0]["text"] as? String) ?? "").isEmpty)
        let rawBodyString = try XCTUnwrap(String(data: try XCTUnwrap(req.httpBody), encoding: .utf8))
        XCTAssertFalse(rawBodyString.contains("input_image"))
        XCTAssertFalse(rawBodyString.contains("data:image/"))

        // Verify `responses.kv_warmup_done` telemetry event.
        let records = try readTelemetryRecords(from: eventsURL)
        let warmupEvents = records.filter { ($0["name"] as? String) == "responses.kv_warmup_done" }
        XCTAssertEqual(warmupEvents.count, 1)
        XCTAssertEqual(warmupEvents[0]["status_code"] as? Int, 200)
        XCTAssertEqual(warmupEvents[0]["elapsed_ms"] as? Int, 420)
        XCTAssertEqual(warmupEvents[0]["input_tokens"] as? Int, 3_420)
        XCTAssertEqual(warmupEvents[0]["cached_tokens"] as? Int, 0)
        XCTAssertEqual(warmupEvents[0]["output_tokens"] as? Int, 1)
        XCTAssertNil(warmupEvents[0]["skipped_reason"])
    }

    // MARK: - 2. Strict Isolation Guarantees (Zero Mutation, Zero Events, Never Blocks Real Turns)

    func testKVWarmupNeverMutatesWindowChainUsageOrEmitsEventsAndYieldsToRealTurn() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let probe = WarmupRequestProbe()
        let eventRecorder = WarmupEventRecorder()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_TIER1_PROMPT",
            sessionID: "iso-01",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_real_turn_1")
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )
        await client.setEventHandler { event in
            Task { await eventRecorder.append(event) }
        }

        // 1. Completed warmup leaves all conversation, chain, usage, and event state untouched.
        await client.prewarmKVCache()
        try? await Task.sleep(nanoseconds: 25_000_000)

        let windowAfterWarmup = await client.conversationSnapshot()
        let committedAfterWarmup = await client.currentCommittedItemCount()
        let syncedAfterWarmup = await client.currentSyncedItemCount()
        let serverRIDAfterWarmup = await client.currentServerResponseID()
        let usageAfterWarmup = await client.currentUsageSummary()
        let eventsAfterWarmup = await eventRecorder.snapshot()

        XCTAssertTrue(windowAfterWarmup.items.isEmpty, "Warmup must never append to conversationWindow")
        XCTAssertEqual(committedAfterWarmup, 0, "Warmup must never mutate committedItemCount")
        XCTAssertEqual(syncedAfterWarmup, 0, "Warmup must never mutate syncedItemCount")
        XCTAssertNil(serverRIDAfterWarmup, "Warmup must never set serverResponseID")
        XCTAssertEqual(usageAfterWarmup.responseCount, 0, "Warmup must never inflate session usageTotals")
        XCTAssertTrue(eventsAfterWarmup.isEmpty, "Warmup must never emit RealtimeEvents")

        // 2. Real turn starting while a slow warmup is in flight cancels warmup and succeeds unblocked.
        await client.setInstructions("STATIC_TIER1_PROMPT_V2")
        await probe.configure(delayNanoseconds: 500_000_000)
        let warmupTask = Task {
            await client.prewarmKVCache()
        }
        await probe.waitForStart(expectedCount: 2)

        try await client.sendUserText("打开备忘录", attachedJPEG: nil, triggerResponse: true)
        let cancelledOutcome = await warmupTask.value
        XCTAssertEqual(cancelledOutcome, .cancelled)

        let cancelledWarmups = await probe.totalCancelled()
        XCTAssertEqual(cancelledWarmups, 1, "Real turn start must cancel in-flight warmup cleanly")

        let serverRIDAfterRealTurn = await client.currentServerResponseID()
        let windowAfterRealTurn = await client.conversationSnapshot()
        let committedAfterRealTurn = await client.currentCommittedItemCount()
        XCTAssertEqual(serverRIDAfterRealTurn, "resp_real_turn_1")
        XCTAssertEqual(windowAfterRealTurn.items.count, 2, "Only the real user + assistant items should be present")
        XCTAssertEqual(committedAfterRealTurn, 2)
    }

    // MARK: - 3. Deduplication: Cooldown, Instruction/Memory Change, Concurrent Burst & Real Turn Skip

    func testKVWarmupDeduplicationCooldownInstructionChangeMemoryRefreshAndRealTurnSkip() async throws {
        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let tempMemoryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kv-warmup-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempMemoryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempMemoryRoot) }

        let vfsMemory = VFSMemoryStore(rootDirectory: tempMemoryRoot)
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let clock = WarmupFakeClock(10_000.0)
        let probe = WarmupRequestProbe()

        let client = ResponsesClient(
            config: cfg,
            sessionID: "dedup-01",
            telemetry: telemetry,
            vfsMemory: vfsMemory,
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_dedup_real_1")
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            },
            nowProvider: { clock.now() }
        )

        // 1. Cold start runs warmup once.
        await client.prewarmKVCache(maxIdleSeconds: 240)
        var httpCount = await probe.count()
        XCTAssertEqual(httpCount, 1)

        // 2. Second call within cooldown (100s < 240s) with unchanged prefix skips HTTP.
        clock.advance(by: 100)
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 1, "Repeat warmup within cooldown must skip HTTP")

        // 3. Past cooldown (total 250s >= 240s) with still no real turn re-runs warmup.
        clock.advance(by: 150)
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 2, "Warmup past maxIdleSeconds before Turn 1 should refresh KV cache")

        // 4. Concurrent burst past cooldown deduplicates to a single HTTP call.
        clock.advance(by: 300)
        await probe.configure(delayNanoseconds: 60_000_000)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await client.prewarmKVCache(maxIdleSeconds: 240)
                }
            }
        }
        await probe.configure(delayNanoseconds: 0)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 3, "Concurrent KV warmup calls for same prefix must coalesce into 1 HTTP request")

        // 5. syncPictureGeometry across different display geometries must NEVER bust Tier-1 KV cache.
        _ = await client.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 3, "syncPictureGeometry must keep Tier-1 byte-identical and NOT trigger redundant warmup")

        // Changing instructions explicitly (before any real turn) allows a fresh warmup.
        await client.setInstructions("EXPLICIT_UPDATED_PREFIX_BEFORE_TURN_1")
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 4, "Changed instructions (new prefix hash) before Turn 1 must trigger fresh warmup")

        // Repeat with unchanged instructions skips HTTP.
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 4)

        // 6. Real turn completes with this prefix -> subsequent warmup MUST skip even past 240s!
        try await client.sendUserText("ping", attachedJPEG: nil, triggerResponse: true)
        clock.advance(by: 600)
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 4, "Once a real turn completed with this prefix, warmup must skip")

        // 7. Memory refresh across resetConversation changes instructions -> allows fresh warmup for new prefix!
        try await vfsMemory.write(.preferences, content: "- User prefers dark mode.\n")
        await client.resetConversation(rotateCacheKey: false)
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 5, "Memory refresh changing instructions hash allows a fresh warmup")

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let skippedReasons = records
            .filter { ($0["name"] as? String) == "responses.kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertTrue(skippedReasons.contains("already_warm"))
        XCTAssertTrue(skippedReasons.contains("in_flight"))
        XCTAssertTrue(skippedReasons.contains("real_turn_completed"))
    }

    // MARK: - 4. Warmup Failures Fail Silently & Never Break Subsequent Real Turns

    func testKVWarmupHTTPAndNetworkErrorsFailSilentlyAndDoNotBreakRealTurns() async throws {
        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let eventRecorder = WarmupEventRecorder()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_FAIL_TEST",
            sessionID: "fail-01",
            telemetry: telemetry,
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_after_warmup_failures", text: "still works\nstop\n")
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )
        await client.setEventHandler { event in
            Task { await eventRecorder.append(event) }
        }

        // HTTP 400
        await probe.configure(
            statusCode: 400,
            responseData: Data("{\"error\":{\"message\":\"Bad request\"}}".utf8),
            error: nil
        )
        await client.prewarmKVCache()

        // HTTP 500
        await probe.configure(
            statusCode: 500,
            responseData: Data("{\"error\":{\"message\":\"Upstream overloaded\"}}".utf8),
            error: nil
        )
        await client.prewarmKVCache()

        // Network error
        await probe.configure(
            statusCode: 0,
            responseData: Data(),
            error: URLError(.timedOut)
        )
        await client.prewarmKVCache()

        try? await Task.sleep(nanoseconds: 25_000_000)
        let execCount = await client.kvWarmupExecutionCount()
        let eventsBeforeRealTurn = await eventRecorder.snapshot()
        XCTAssertEqual(execCount, 0, "Failed warmups must not count as warmed or block future retries")
        XCTAssertTrue(eventsBeforeRealTurn.isEmpty, "Warmup errors must never emit .error to listeners")

        // Real turn immediately afterward must succeed cleanly.
        try await client.sendUserText("继续工作", attachedJPEG: nil, triggerResponse: true)
        let serverRID = await client.currentServerResponseID()
        XCTAssertEqual(serverRID, "resp_after_warmup_failures")

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let warmupEvents = records.filter { ($0["name"] as? String) == "responses.kv_warmup_done" }
        XCTAssertEqual(warmupEvents.count, 3)
        XCTAssertEqual(warmupEvents.compactMap { $0["status_code"] as? Int }, [400, 500, 0])
        XCTAssertTrue(warmupEvents.allSatisfy { !(($0["error"] as? String) ?? "").isEmpty })
    }

    // MARK: - 5. Env Toggle & XCTest Auto-Disable Guard

    func testKVWarmupEnvToggleAndXCTestAutoDisableGuard() async throws {
        // EnvConfig defaults & parsing
        XCTAssertTrue(EnvConfig(values: [:]).kvWarmupEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_KV_WARMUP": "1"]).kvWarmupEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_KV_WARMUP": "true"]).kvWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_KV_WARMUP": "0"]).kvWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_KV_WARMUP": "false"]).kvWarmupEnabled)

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        // 1. Disabled via SKYDIVE_KV_WARMUP=0 even with executor override injected.
        let disabledCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0"
        ])
        let telemetry = TelemetryLogger(config: disabledCfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let disabledClient = ResponsesClient(
            config: disabledCfg,
            instructions: "STATIC",
            telemetry: telemetry,
            kvWarmupExecutorOverride: { req in try await probe.handle(req) }
        )
        await disabledClient.prewarmKVCache()
        let disabledCount = await probe.count()
        XCTAssertEqual(disabledCount, 0)

        // 2. Under XCTestCase without an injected kvWarmupExecutorOverride, must skip without live network I/O.
        let liveLookingCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://nonexistent.invalid.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "1"
        ])
        let guardedClient = ResponsesClient(
            config: liveLookingCfg,
            instructions: "STATIC",
            telemetry: telemetry
        )
        await guardedClient.prewarmKVCache()
        let guardedExecCount = await guardedClient.kvWarmupExecutionCount()
        XCTAssertEqual(guardedExecCount, 0)

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let skipped = records
            .filter { ($0["name"] as? String) == "responses.kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertEqual(skipped, ["disabled", "xctest_disabled"])
    }

    // MARK: - 6. ResponsesVoiceDirectTransport Lifecycle Triggers, Cancellation & Geometry Prediction

    func testTransportConnectSyncGeometryVoiceConnectAndDisconnectCancellation() async throws {
        // Verify pure display geometry prediction matches ScreenCaptureManager + SessionCaptureCoordinator formulas.
        let mbp14 = try XCTUnwrap(ResponsesVoiceDirectTransport.predictPictureGeometry(
            logicalWidth: 1512,
            logicalHeight: 982,
            backingScale: 2.0,
            captureMaxWidth: 1056
        ))
        XCTAssertEqual(mbp14.width, 1056)
        XCTAssertEqual(mbp14.height, 686)
        XCTAssertEqual(mbp14.displayPointsPerPixel, 1.43, accuracy: 0.001)

        let ext4k = try XCTUnwrap(ResponsesVoiceDirectTransport.predictPictureGeometry(
            logicalWidth: 2560,
            logicalHeight: 1440,
            backingScale: 2.0,
            captureMaxWidth: 1056
        ))
        XCTAssertEqual(ext4k.width, 1056)
        XCTAssertEqual(ext4k.height, 594)
        XCTAssertEqual(ext4k.displayPointsPerPixel, 2.42, accuracy: 0.001)

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let probe = WarmupRequestProbe()
        let mockSTT = WarmupMockTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_transport_1")
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        // 1. connect() kicks off background KV warmup for initial prefix (bounded to 1).
        try await transport.connect()
        let warmed1 = await waitUntil { await probe.count() == 1 }
        XCTAssertTrue(warmed1, "connect() must asynchronously warm Tier-1 KV cache")

        // 2. connectVoiceIfNeeded() deduplicates against the already-warmed prefix (no duplicate HTTP).
        try await transport.connectVoiceIfNeeded()
        try? await Task.sleep(nanoseconds: 40_000_000)
        var count = await probe.count()
        XCTAssertEqual(count, 1, "connectVoiceIfNeeded() must not re-warm an already-warm prefix")

        // 3. syncPictureGeometry across different display geometries must keep Tier-1 immutable
        //    and NEVER bust KV cache or trigger redundant re-warmups.
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 686,
            displayPointsPerPixel: 1.43,
            cursorSpeedPreset: .balanced
        )
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .fast
        )
        try? await Task.sleep(nanoseconds: 40_000_000)
        count = await probe.count()
        XCTAssertEqual(count, 1, "Geometry/preset changes must not invalidate Tier-1 or trigger re-warmups")

        // 4. disconnect() cancels an in-flight KV warmup cleanly.
        await probe.configure(delayNanoseconds: 500_000_000)
        await responses.setInstructions("EXPLICIT_NEW_PREFIX_FOR_DISCONNECT_CANCEL")
        let warmupTask = Task {
            await transport.prewarmKVCache(maxIdleSeconds: 0)
        }
        await probe.waitForStart(expectedCount: 2)
        await transport.disconnect()
        _ = await warmupTask.value

        let cancelled = await waitUntil { await probe.totalCancelled() >= 1 }
        XCTAssertTrue(cancelled, "disconnect() must cancel any in-flight KV warmup task cleanly")
    }

    // MARK: - 7. Review P1: Auth-Await Reentrancy Guard & Post-Auth Prefix Accounting

    func testKVWarmupBlockedDuringCreateResponseAuthAwaitAndRecordsPostAuthPrefix() async throws {
        actor AuthPauseGate {
            private var pauseNextCall = false
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func armPause() {
                pauseNextCall = true
                entered = false
            }

            func resolveHeaders() async -> [String: String] {
                if pauseNextCall {
                    pauseNextCall = false
                    entered = true
                    if let waiter = enteredWaiter {
                        enteredWaiter = nil
                        waiter.resume()
                    }
                    await withCheckedContinuation { cont in
                        releaseWaiter = cont
                    }
                }
                return ["api-key": "mock-key"]
            }

            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { cont in
                    enteredWaiter = cont
                }
            }

            func release() {
                if let waiter = releaseWaiter {
                    releaseWaiter = nil
                    waiter.resume()
                }
            }
        }

        actor HeadCounter {
            private(set) var count = 0
            func record() -> Int {
                count += 1
                return 405
            }
        }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let authGate = AuthPauseGate()
        let headCounter = HeadCounter()
        let probe = WarmupRequestProbe()

        let client = ResponsesClient(
            config: cfg,
            instructions: "PRE_AUTH_INSTRUCTIONS",
            sessionID: "auth-reentrancy-01",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: {
                await authGate.resolveHeaders()
            },
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_post_auth")
            },
            prewarmHandlerOverride: { _ in
                await headCounter.record()
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )

        // Pause Turn 1 inside `await resolveAuthHeaders()` (`isPreparingResponse == true`, `activeStreamTask == nil`).
        await authGate.armPause()
        let turnTask = Task {
            try await client.sendUserText("执行操作", attachedJPEG: nil, triggerResponse: true)
        }
        await authGate.waitUntilEntered()

        // Concurrent KV warmup and HEAD connection prewarm must both be blocked by `isPreparingResponse`.
        let duringAuthOutcome = await client.prewarmKVCache()
        await client.prewarmConnection(maxIdleSeconds: 0)
        XCTAssertEqual(duringAuthOutcome, .skippedActiveTurn)
        let warmupCountDuringAuth = await probe.count()
        let headCountDuringAuth = await headCounter.count
        XCTAssertEqual(warmupCountDuringAuth, 0, "KV warmup must not fire during createResponse() auth await")
        XCTAssertEqual(headCountDuringAuth, 0, "HEAD prewarm must not fire during createResponse() auth await")

        // Mutate instructions while paused in auth await so the actual payload built post-auth uses the new prefix.
        await client.setInstructions("POST_AUTH_INSTRUCTIONS")
        await authGate.release()
        try await turnTask.value

        // Post-auth prefix actually sent over the wire must be marked as real-turn completed.
        let postAuthOutcome = await client.prewarmKVCache()
        XCTAssertEqual(postAuthOutcome, .skippedRealTurnCompleted)
        let countAfterPostAuthCheck = await probe.count()
        XCTAssertEqual(countAfterPostAuthCheck, 0)

        // Pre-auth prefix was never sent over the wire, so switching back allows a warmup.
        await client.setInstructions("PRE_AUTH_INSTRUCTIONS")
        let preAuthOutcome = await client.prewarmKVCache()
        XCTAssertEqual(preAuthOutcome, .warmed)
        let finalWarmupCount = await probe.count()
        XCTAssertEqual(finalWarmupCount, 1)
    }

    // MARK: - 8. Review P1: XCTest HEAD Guard & Post-Disconnect URLSession Non-Recreation

    func testPrewarmConnectionSkipsLiveNetworkUnderXCTestAndNeverRecreatesBridgeAfterDisconnect() async throws {
        actor CallCounter {
            private(set) var count = 0
            func increment() { count += 1 }
        }

        // 1. Under XCTest with NO prewarmHandlerOverride and NO streamExecutorOverride, prewarmConnection
        //    must return BEFORE auth resolution and NEVER touch the network or create URLSession bridge.
        let authCalls = CallCounter()
        let unreachableCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://nonexistent.invalid.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let guardedClient = ResponsesClient(
            config: unreachableCfg,
            instructions: "XCTEST_HEAD_GUARD",
            telemetry: TelemetryLogger(config: unreachableCfg, enabledOverride: false),
            headersProviderOverride: {
                await authCalls.increment()
                return ["api-key": "mock-key"]
            }
        )
        await guardedClient.prewarmConnection(maxIdleSeconds: 0)
        let authCount = await authCalls.count
        let execCount = await guardedClient.prewarmExecutionCount()
        let hasBridgeGuarded = await guardedClient.hasActiveStreamBridgeForTesting()
        XCTAssertEqual(authCount, 0, "prewarmConnection under XCTest without override must skip before auth resolution")
        XCTAssertEqual(execCount, 0)
        XCTAssertFalse(hasBridgeGuarded, "prewarmConnection under XCTest must never allocate URLSession bridge")

        // 2. Explicit disconnect() prevents subsequent prewarmConnection() / prewarmKVCache() from firing
        //    or recreating streamBridge until reconnected.
        let headCalls = CallCounter()
        let probe = WarmupRequestProbe()
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let client = ResponsesClient(
            config: cfg,
            instructions: "DISCONNECT_GUARD",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            prewarmHandlerOverride: { _ in
                await headCalls.increment()
                return 405
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )

        try await client.connect()
        let bridgeAfterConnect = await client.hasActiveStreamBridgeForTesting()
        XCTAssertTrue(bridgeAfterConnect)

        await client.disconnect()
        let bridgeAfterDisconnect = await client.hasActiveStreamBridgeForTesting()
        XCTAssertFalse(bridgeAfterDisconnect)

        let disconnectedOutcome = await client.prewarmKVCache()
        await client.prewarmConnection(maxIdleSeconds: 0)
        XCTAssertEqual(disconnectedOutcome, .disconnected)
        let headCountAfterDisconnect = await headCalls.count
        let warmupCountAfterDisconnect = await probe.count()
        let bridgeAfterBlockedPrewarms = await client.hasActiveStreamBridgeForTesting()
        XCTAssertEqual(headCountAfterDisconnect, 0, "HEAD must not fire after explicit disconnect()")
        XCTAssertEqual(warmupCountAfterDisconnect, 0, "KV warmup must not fire after explicit disconnect()")
        XCTAssertFalse(bridgeAfterBlockedPrewarms, "disconnect() must prevent prewarm from recreating streamBridge")

        // Re-connecting clears explicit disconnect state so warmup succeeds again.
        try await client.connect()
        let reconnectedOutcome = await client.prewarmKVCache()
        XCTAssertEqual(reconnectedOutcome, .warmed)
        let warmupCountAfterReconnect = await probe.count()
        XCTAssertEqual(warmupCountAfterReconnect, 1)
    }

    // MARK: - 9. Review P1/P2: Outcome-Gated HEAD Fallback & Pre-Cancelled Task Guard

    func testTransportPrewarmDoesNotFallThroughToHeadOnActiveTurnCancelledOrDisconnected() async throws {
        actor HeadCounter {
            private(set) var count = 0
            func record() -> Int {
                count += 1
                return 405
            }
        }

        actor TurnAuthGate {
            private var shouldPause = false
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func arm() {
                shouldPause = true
                entered = false
            }

            func resolve() async -> [String: String] {
                if shouldPause {
                    shouldPause = false
                    entered = true
                    if let w = enteredWaiter {
                        enteredWaiter = nil
                        w.resume()
                    }
                    await withCheckedContinuation { cont in
                        releaseWaiter = cont
                    }
                }
                return ["api-key": "mock-key"]
            }

            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { cont in
                    enteredWaiter = cont
                }
            }

            func release() {
                if let w = releaseWaiter {
                    releaseWaiter = nil
                    w.resume()
                }
            }
        }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let headCounter = HeadCounter()
        let authGate = TurnAuthGate()
        let probe = WarmupRequestProbe()
        let mockSTT = WarmupMockTranscriptionTransport()

        let responses = ResponsesClient(
            config: cfg,
            instructions: "OUTCOME_GATE_V1",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: {
                await authGate.resolve()
            },
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_outcome_gate")
            },
            prewarmHandlerOverride: { _ in
                await headCounter.record()
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        // 1. Pre-cancelled task at top of prewarmKVCache returns .cancelled with 0 HTTP calls.
        let preCancelledTask = Task<ResponsesKVWarmupOutcome, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await responses.prewarmKVCache()
        }
        let preCancelledOutcome = await preCancelledTask.value
        XCTAssertEqual(preCancelledOutcome, .cancelled)
        let preCancelledProbeCount = await probe.count()
        XCTAssertEqual(preCancelledProbeCount, 0)

        // 2. `.disconnected` must NOT fall through to HEAD.
        await transport.disconnect()
        await transport.prewarmResponsesConnection(maxIdleSeconds: 0)
        var headCount = await headCounter.count
        XCTAssertEqual(headCount, 0, "Disconnected KV warmup must not fall through to HEAD")

        // 3. `.cancelled` (in-flight prewarmResponsesConnection cancelled by disconnect()) must NOT fall through to HEAD.
        await probe.configure(delayNanoseconds: 500_000_000)
        try await responses.connect()
        let explicitPrewarm = Task {
            await transport.prewarmResponsesConnection(maxIdleSeconds: 0)
        }
        await probe.waitForStart(expectedCount: 1)
        await transport.disconnect()
        await explicitPrewarm.value
        headCount = await headCounter.count
        XCTAssertEqual(headCount, 0, "Cancelled KV warmup must not fall through to HEAD")

        // 4. `.skippedActiveTurn` must NOT fall through to HEAD.
        await probe.configure(delayNanoseconds: 0)
        try await transport.connect()
        // Wait for connect()'s initial background warmup to complete before arming the Turn 1 auth gate.
        let initialConnectWarmed = await waitUntil { await responses.kvWarmupExecutionCount() == 1 }
        XCTAssertTrue(initialConnectWarmed)
        await responses.setInstructions("OUTCOME_GATE_V2")
        await authGate.arm()
        let activeTurn = Task {
            try await transport.sendUserText("检查状态", attachedJPEG: nil, triggerResponse: true)
        }
        await authGate.waitUntilEntered()
        await transport.prewarmResponsesConnection(maxIdleSeconds: 0)
        headCount = await headCounter.count
        XCTAssertEqual(headCount, 0, "Active-turn skipped KV warmup must not fall through to HEAD")
        await authGate.release()
        try await activeTurn.value
    }

    // MARK: - 10. Visual Speech-Start KV Warmup: Prefix Alignment, Exact Reuse, Staleness Guards & Flicker Protection

    private func makeSyntheticVisualFrame(
        displayID: CGDirectDisplayID = 101,
        pictureWidth: Int = 1280,
        pictureHeight: Int = 720,
        screenWidth: Double = 2560,
        screenHeight: Double = 1440,
        backingScale: Double = 2.0,
        lumaFill: UInt8,
        badgeRect: CGRect? = nil,
        jpegBytes: Data,
        activeAppPID: pid_t? = 7001,
        activeWindowID: CGWindowID? = 8001,
        capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: pictureWidth,
            height: pictureHeight,
            bitsPerComponent: 8,
            bytesPerRow: pictureWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let norm = CGFloat(lumaFill) / 255.0
        ctx.setFillColor(red: norm, green: norm, blue: norm, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: pictureWidth, height: pictureHeight))
        if let badgeRect {
            ctx.setFillColor(red: 1.0, green: 0.1, blue: 0.1, alpha: 1.0)
            ctx.fill(badgeRect)
        }
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let geometry = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: pictureWidth,
            imageHeight: pictureHeight,
            backingScaleFactor: backingScale
        )
        let thumbnail = [UInt8](repeating: lumaFill, count: 32 * 20)
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: jpegBytes,
            geometry: geometry,
            thumbnail: thumbnail,
            capturedAt: capturedAt,
            capturedAtMonotonic: 100.0,
            frameGeneration: 1,
            activeWindowID: activeWindowID,
            activeAppPID: activeAppPID,
            windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800)
        )
    }

    @MainActor
    private func makeIsolatedAppState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.visual.kv.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func canonicalJSON(_ obj: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func testVisualKVWarmupByteForBytePrefixAlignmentForTurn1AndChainedTurn2AndIsolation() async throws {
        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-azure-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let eventRecorder = WarmupEventRecorder()
        let clock = WarmupFakeClock(20_000.0)

        actor RealStreamProbe {
            var bodies: [[String: Any]] = []
            var nextResponseIDs: [String] = ["resp_visual_t1", "resp_visual_t2"]
            func record(_ req: URLRequest) throws -> String {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
                return nextResponseIDs.isEmpty ? "resp_visual_extra" : nextResponseIDs.removeFirst()
            }
            func snapshot() -> [[String: Any]] { bodies }
        }
        let realProbe = RealStreamProbe()

        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "visual-prefix-01",
            telemetry: telemetry,
            memorySnapshot: "- User prefers dark theme.",
            streamExecutorOverride: { req in
                let rid = try await realProbe.record(req)
                return self.makeRealTurnSSEResponse(responseID: rid, text: "stop\n")
            },
            kvWarmupExecutorOverride: { req in
                clock.advance(by: 0.35)
                return try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        await client.setEventHandler { event in
            Task { await eventRecorder.append(event) }
        }
        // Sync realistic non-1.0 ptScale display geometry (1280x720 picture -> 2560x1440 screen, ppp = 2.0).
        _ = await client.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )

        let screen1 = Data("fake-jpeg-screen-turn-1-static-bytes".utf8)
        await warmupProbe.configure(
            statusCode: 200,
            responseData: WarmupRequestProbe.makeSuccessJSON(
                responseID: "resp_vis_warm_1",
                inputTokens: 4_920,
                cachedTokens: 3_886,
                outputTokens: 1
            )
        )
        let warm1Outcome = await client.prewarmVisualKVCache(jpegData: screen1)
        XCTAssertEqual(warm1Outcome, .warmed)

        // Strict isolation: zero mutation of conversationWindow, chain, usage, or emitted events.
        let windowAfterWarmup = await client.conversationSnapshot()
        let committedAfterWarmup = await client.currentCommittedItemCount()
        let syncedAfterWarmup = await client.currentSyncedItemCount()
        let serverRIDAfterWarmup = await client.currentServerResponseID()
        let usageAfterWarmup = await client.currentUsageSummary()
        let eventsAfterWarmup = await eventRecorder.snapshot()
        XCTAssertTrue(windowAfterWarmup.items.isEmpty)
        XCTAssertEqual(committedAfterWarmup, 0)
        XCTAssertEqual(syncedAfterWarmup, 0)
        XCTAssertNil(serverRIDAfterWarmup)
        XCTAssertEqual(usageAfterWarmup.responseCount, 0)
        XCTAssertTrue(eventsAfterWarmup.isEmpty)

        // Real t001-r01 turn with dynamic Turn State text AFTER the exact same screenshot bytes.
        try await client.sendUserText(
            "[Skydive Turn State]\nDate: 2026-12-29\nTime: 22:10:05\nMonotonic: 4512.33s\n\nUser request:\n打开 Teams",
            attachedImages: [ScreenImageAttachment(jpegData: screen1)],
            triggerResponse: true
        )

        let warmupBodies1 = try await warmupProbe.decodedBodies()
        let realBodies1 = await realProbe.snapshot()
        XCTAssertEqual(warmupBodies1.count, 1)
        XCTAssertEqual(realBodies1.count, 1)

        let w1 = warmupBodies1[0]
        let r1 = realBodies1[0]
        XCTAssertEqual(w1["store"] as? Bool, false)
        XCTAssertEqual(w1["stream"] as? Bool, false)
        XCTAssertEqual(w1["max_output_tokens"] as? Int, 16)
        XCTAssertEqual(w1["model"] as? String, r1["model"] as? String)
        XCTAssertEqual(w1["instructions"] as? String, r1["instructions"] as? String)
        XCTAssertEqual(w1["prompt_cache_key"] as? String, r1["prompt_cache_key"] as? String)
        XCTAssertEqual(try canonicalJSON(try XCTUnwrap(w1["reasoning"])), try canonicalJSON(try XCTUnwrap(r1["reasoning"])))
        XCTAssertNil(w1["previous_response_id"])
        XCTAssertNil(r1["previous_response_id"])

        let w1Input = try XCTUnwrap(w1["input"] as? [[String: Any]])
        let r1Input = try XCTUnwrap(r1["input"] as? [[String: Any]])
        XCTAssertEqual(w1Input.count, 1)
        XCTAssertEqual(r1Input.count, 1)
        XCTAssertEqual(w1Input[0]["role"] as? String, "user")
        XCTAssertEqual(r1Input[0]["role"] as? String, "user")

        let w1Content = try XCTUnwrap(w1Input[0]["content"] as? [[String: Any]])
        let r1Content = try XCTUnwrap(r1Input[0]["content"] as? [[String: Any]])
        XCTAssertEqual(w1Content.count, 2)
        XCTAssertEqual(r1Content.count, 2)
        // input_image MUST come FIRST (index 0), BEFORE dynamic input_text (index 1), and match byte-for-byte!
        XCTAssertEqual(w1Content[0]["type"] as? String, "input_image")
        XCTAssertEqual(r1Content[0]["type"] as? String, "input_image")
        XCTAssertEqual(try canonicalJSON(w1Content[0]), try canonicalJSON(r1Content[0]))
        XCTAssertEqual(w1Content[1]["type"] as? String, "input_text")
        XCTAssertEqual(r1Content[1]["type"] as? String, "input_text")
        XCTAssertTrue(((r1Content[1]["text"] as? String) ?? "").contains("打开 Teams"))

        // Turn 2 (chained via previous_response_id == "resp_visual_t1"):
        // Visual warmup MUST carry the exact same `previous_response_id` with `store: false`,
        // matching Turn 2's delta prefix through `input_image` byte-for-byte without polluting the chain.
        let screen2 = Data("fake-jpeg-screen-turn-2-chained-bytes".utf8)
        let warm2Outcome = await client.prewarmVisualKVCache(jpegData: screen2)
        XCTAssertEqual(warm2Outcome, .warmed)
        let ridBeforeTurn2 = await client.currentServerResponseID()
        XCTAssertEqual(ridBeforeTurn2, "resp_visual_t1")

        try await client.sendUserText(
            "[Skydive Turn State]\nDate: 2026-12-29\nTime: 22:10:20\n\nUser request:\n点发送",
            attachedImages: [ScreenImageAttachment(jpegData: screen2)],
            triggerResponse: true
        )

        let warmupBodies2 = try await warmupProbe.decodedBodies()
        let realBodies2 = await realProbe.snapshot()
        XCTAssertEqual(warmupBodies2.count, 2)
        XCTAssertEqual(realBodies2.count, 2)
        let w2 = warmupBodies2[1]
        let r2 = realBodies2[1]
        XCTAssertEqual(w2["store"] as? Bool, false)
        XCTAssertEqual(w2["previous_response_id"] as? String, "resp_visual_t1")
        XCTAssertEqual(r2["previous_response_id"] as? String, "resp_visual_t1")
        let w2Content = try XCTUnwrap((try XCTUnwrap(w2["input"] as? [[String: Any]])).first?["content"] as? [[String: Any]])
        let r2Content = try XCTUnwrap((try XCTUnwrap(r2["input"] as? [[String: Any]])).first?["content"] as? [[String: Any]])
        XCTAssertEqual(w2Content[0]["type"] as? String, "input_image")
        XCTAssertEqual(try canonicalJSON(w2Content[0]), try canonicalJSON(r2Content[0]))

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let visualWarmupEvents = records.filter { ($0["name"] as? String) == "responses.visual_kv_warmup_done" }
        XCTAssertEqual(visualWarmupEvents.count, 2)
        XCTAssertEqual(visualWarmupEvents[0]["status_code"] as? Int, 200)
        XCTAssertEqual(visualWarmupEvents[0]["elapsed_ms"] as? Int, 350)
        XCTAssertEqual(visualWarmupEvents[0]["input_tokens"] as? Int, 4_920)
        XCTAssertEqual(visualWarmupEvents[0]["cached_tokens"] as? Int, 3_886)
        XCTAssertEqual(visualWarmupEvents[0]["output_tokens"] as? Int, 1)
        XCTAssertNil(visualWarmupEvents[0]["skipped_reason"])
    }

    @MainActor
    func testVisualKVWarmupEndToEndDesktopSessionSpeechStartWarmsAndReusesExactStaticJPEG() async throws {
        final class LockedFrameBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CapturedFrame
            private var count = 0
            init(_ initial: CapturedFrame) { self.value = initial }
            func next() -> CapturedFrame {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return value
            }
            func set(_ frame: CapturedFrame) {
                lock.lock()
                value = frame
                lock.unlock()
            }
            var calls: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(30_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "e2e-visual-static",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_e2e_static_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegWarm = Data("warmed-exact-jpeg-bytes-turn-1".utf8)
        let frameWarm = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 80,
            jpegBytes: jpegWarm,
            capturedAt: clock.now()
        )
        let frameBox = LockedFrameBox(frameWarm)

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frameBox.next() },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.recentStreamThumbnailsProvider = { _ in
            [
                ScreenCaptureManager.StreamThumbnailSample(
                    sequence: 10,
                    displayID: 101,
                    timestamp: clock.now() - 0.1,
                    thumbnail: frameWarm.thumbnail
                )
            ]
        }
        // Subcase A: Live SCStream confirms same static sequence -> direct reuse with 0 extra captures.
        session.liveStreamThumbnailSampleProvider = { _ in
            ScreenCaptureManager.StreamThumbnailSample(
                sequence: 10,
                displayID: 101,
                timestamp: clock.now(),
                thumbnail: frameWarm.thumbnail
            )
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_vis_1")
        let warmedA = await waitUntil {
            await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil
        }
        XCTAssertTrue(warmedA, "speech_started on static screen must warm visual KV cache and store warmedSpeechStartFrame")
        XCTAssertEqual(session.warmedSpeechStartFrame?.frameHash, WarmedSpeechStartFrame.sha256Hex(jpegWarm))
        XCTAssertEqual(session.warmedSpeechStartFrame?.dataURL, "data:image/jpeg;base64,\(jpegWarm.base64EncodedString())")

        clock.advance(by: 1.15)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_vis_1")
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: true), telemetryUtteranceID: "u_vis_1")
        let turn1Done = await waitUntil {
            await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening
        }
        XCTAssertTrue(turn1Done)
        XCTAssertEqual(frameBox.calls, 1, "Static SCStream sequence should reuse warmed frame directly without extra capture")

        let warmupBodiesA = try await warmupProbe.decodedBodies()
        let realBodiesA = await realWire.snapshot()
        XCTAssertEqual(warmupBodiesA[0]["instructions"] as? String, realBodiesA[0]["instructions"] as? String)
        let warmImgA = try XCTUnwrap(((warmupBodiesA[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        let realImgA = try XCTUnwrap(((realBodiesA[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(warmImgA["type"] as? String, "input_image")
        XCTAssertEqual(try canonicalJSON(warmImgA), try canonicalJSON(realImgA))

        // Subcase B: Fresh-capture verification path (SCStream sample unavailable -> nil) where fresh
        // capture renders pixel-for-pixel identical CGImage pixels with minor JPEG re-encode drift:
        // DesktopSession MUST substitute exact warmed JPEG bytes so zero re-encode drift breaks KV cache!
        clock.advance(by: 5.0)
        let jpegWarmB = Data("warmed-exact-jpeg-bytes-turn-2".utf8)
        let jpegFreshReencodedB = Data("fresh-reencoded-drift-bytes-turn-2".utf8)
        XCTAssertNotEqual(jpegWarmB, jpegFreshReencodedB)

        let frameWarmB = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 90,
            jpegBytes: jpegWarmB,
            capturedAt: clock.now()
        )
        let frameFreshStaticB = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 90, // pixel-identical CGImage; only JPEG container bytes drifted on re-encode
            jpegBytes: jpegFreshReencodedB,
            capturedAt: clock.now() + 1.15
        )
        frameBox.set(frameWarmB)
        session.liveStreamThumbnailSampleProvider = { _ in nil }

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_vis_2")
        let warmedB = await waitUntil {
            await warmupProbe.count() == 2 && session.warmedSpeechStartFrame?.jpegData == jpegWarmB
        }
        XCTAssertTrue(warmedB)

        // Swap capture hook to return the freshly re-encoded static frame on turn.start.
        frameBox.set(frameFreshStaticB)
        clock.advance(by: 1.15)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_vis_2")
        session.dispatchEventForTesting(.userTranscript("查看消息", isFinal: true), telemetryUtteranceID: "u_vis_2")
        let turn2Done = await waitUntil {
            await realWire.snapshot().count == 2 && !session.isCommandRunnerActive && state.phase == .listening
        }
        XCTAssertTrue(turn2Done)

        let warmupBodiesB = try await warmupProbe.decodedBodies()
        let realBodiesB = await realWire.snapshot()
        let warmImgB = try XCTUnwrap(((warmupBodiesB[1]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        let realImgB = try XCTUnwrap(((realBodiesB[1]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(
            realImgB["image_url"] as? String,
            "data:image/jpeg;base64,\(jpegWarmB.base64EncodedString())",
            "Fresh-capture static match must substitute exact warmed JPEG bytes to prevent re-encode KV drift"
        )
        XCTAssertEqual(try canonicalJSON(warmImgB), try canonicalJSON(realImgB))

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let turnInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        }
        XCTAssertEqual(turnInputs.count, 2)
        XCTAssertEqual(turnInputs[0]["reused_warmed_screenshot"] as? Bool, true)
        XCTAssertEqual(turnInputs[1]["reused_warmed_screenshot"] as? Bool, true)
    }

    @MainActor
    func testVisualKVWarmupRejectsChangedScreenExpiredTTLDisplaySwitchAndMovingDesktop() async throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(40_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "e2e-visual-reject",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_reject_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegDark = Data("dark-warmed-frame".utf8)
        let jpegBright = Data("bright-changed-frame".utf8)
        let jpegExpiredFresh = Data("expired-ttl-fresh-frame".utf8)
        let jpegDisplay2 = Data("display-202-fresh-frame".utf8)

        let frameDark = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 20, jpegBytes: jpegDark, capturedAt: clock.now())
        let activeFrame = LockedBox(frameDark)
        let activeDisplay = LockedBox<CGDirectDisplayID>(101)
        let liveSample = LockedBox<ScreenCaptureManager.StreamThumbnailSample?>(
            ScreenCaptureManager.StreamThumbnailSample(sequence: 1, displayID: 101, timestamp: clock.now(), thumbnail: frameDark.thumbnail)
        )
        let recentSamples = LockedBox<[ScreenCaptureManager.StreamThumbnailSample]>([])

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in activeFrame.value },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { activeDisplay.value }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in liveSample.value }
        session.recentStreamThumbnailsProvider = { _ in recentSamples.value }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        // Subcase A: Screen changes (dark -> bright, maxBlockMAD = 200 >= 2.0) before turn.start -> MUST reject warmed frame!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_chg")
        let warmed1 = await waitUntil { await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed1)

        clock.advance(by: 1.0)
        let frameBright = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 220, jpegBytes: jpegBright, capturedAt: clock.now())
        activeFrame.value = frameBright
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 2, displayID: 101, timestamp: clock.now(), thumbnail: frameBright.thumbnail)

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_chg")
        session.dispatchEventForTesting(.userTranscript("点按钮", isFinal: true), telemetryUtteranceID: "u_chg")
        let t1Done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t1Done)
        let bodies1 = await realWire.snapshot()
        let img1 = try XCTUnwrap(((bodies1[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img1["image_url"] as? String, "data:image/jpeg;base64,\(jpegBright.base64EncodedString())")

        // Subcase B: TTL expires (> 8s) -> MUST discard warmed frame and capture fresh!
        clock.advance(by: 5.0)
        let frameT2Warm = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 60, jpegBytes: jpegDark, capturedAt: clock.now())
        activeFrame.value = frameT2Warm
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 3, displayID: 101, timestamp: clock.now(), thumbnail: frameT2Warm.thumbnail)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_ttl")
        let warmed2 = await waitUntil { await warmupProbe.count() == 2 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed2)

        // Advance past 8s TTL.
        clock.advance(by: 9.0)
        let frameT2Fresh = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 60, jpegBytes: jpegExpiredFresh, capturedAt: clock.now())
        activeFrame.value = frameT2Fresh

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_ttl")
        session.dispatchEventForTesting(.userTranscript("继续", isFinal: true), telemetryUtteranceID: "u_ttl")
        let t2Done = await waitUntil { await realWire.snapshot().count == 2 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t2Done)
        let bodies2 = await realWire.snapshot()
        let img2 = try XCTUnwrap(((bodies2[1]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img2["image_url"] as? String, "data:image/jpeg;base64,\(jpegExpiredFresh.base64EncodedString())")

        // Subcase C: Display switch (101 -> 202) before turn.start -> MUST discard Display 101 warmed frame!
        clock.advance(by: 5.0)
        let frameT3Warm = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 100, jpegBytes: jpegDark, capturedAt: clock.now())
        activeFrame.value = frameT3Warm
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 4, displayID: 101, timestamp: clock.now(), thumbnail: frameT3Warm.thumbnail)

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_disp")
        let warmed3 = await waitUntil { await warmupProbe.count() == 3 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed3)

        clock.advance(by: 0.8)
        activeDisplay.value = 202
        let frameT3Disp2 = try makeSyntheticVisualFrame(displayID: 202, lumaFill: 140, jpegBytes: jpegDisplay2, capturedAt: clock.now())
        activeFrame.value = frameT3Disp2
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 5, displayID: 202, timestamp: clock.now(), thumbnail: frameT3Disp2.thumbnail)

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_disp")
        session.dispatchEventForTesting(.userTranscript("看副屏", isFinal: true), telemetryUtteranceID: "u_disp")
        let t3Done = await waitUntil { await realWire.snapshot().count == 3 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t3Done)
        let bodies3 = await realWire.snapshot()
        let img3 = try XCTUnwrap(((bodies3[2]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img3["image_url"] as? String, "data:image/jpeg;base64,\(jpegDisplay2.base64EncodedString())")

        // Subcase D: Moving desktop at speech_started skips visual KV warmup cleanly (`screen_moving`).
        clock.advance(by: 5.0)
        recentSamples.value = [
            ScreenCaptureManager.StreamThumbnailSample(sequence: 10, displayID: 202, timestamp: clock.now() - 0.12, thumbnail: [UInt8](repeating: 30, count: 640)),
            ScreenCaptureManager.StreamThumbnailSample(sequence: 11, displayID: 202, timestamp: clock.now() - 0.04, thumbnail: [UInt8](repeating: 190, count: 640))
        ]
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_moving")
        let movingCaptured = await waitUntil { session.prewarmedFrame != nil }
        XCTAssertTrue(movingCaptured)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let warmupCountAfterMoving = await warmupProbe.count()
        XCTAssertEqual(warmupCountAfterMoving, 3, "Actively moving desktop must skip visual KV warmup")
        XCTAssertNil(session.warmedSpeechStartFrame)

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let turnInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        }
        XCTAssertEqual(turnInputs.count, 3)
        XCTAssertEqual(turnInputs.compactMap { $0["reused_warmed_screenshot"] as? Bool }, [false, false, false])
        let skippedReasons = records
            .filter { ($0["name"] as? String) == "responses.visual_kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertTrue(skippedReasons.contains("screen_moving"))
    }

    @MainActor
    func testVisualKVWarmupSkipsActiveTurnRapidVADFlickerKillSwitchTextTurnAndCancelsOnTurnStart() async throws {
        // 1. EnvConfig toggle parsing for SKYDIVE_VISUAL_KV_WARMUP
        XCTAssertTrue(EnvConfig(values: [:]).visualKVWarmupEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "1"]).visualKVWarmupEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "true"]).visualKVWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "0"]).visualKVWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "false"]).visualKVWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "off"]).visualKVWarmupEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_VISUAL_KV_WARMUP": "disabled"]).visualKVWarmupEnabled)

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let clock = WarmupFakeClock(50_000.0)

        // 2. Kill-switch SKYDIVE_VISUAL_KV_WARMUP=0 prevents warmup HTTP calls.
        let disabledCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "0"
        ])
        let telemetry = TelemetryLogger(config: disabledCfg, enabledOverride: true, eventsFileURL: eventsURL)
        let disabledProbe = WarmupRequestProbe()
        let disabledClient = ResponsesClient(
            config: disabledCfg,
            instructions: "DISABLED_VISUAL",
            telemetry: telemetry,
            kvWarmupExecutorOverride: { req in try await disabledProbe.handle(req) },
            nowProvider: { clock.now() }
        )
        let disabledOutcome = await disabledClient.prewarmVisualKVCache(jpegData: Data("img".utf8))
        XCTAssertEqual(disabledOutcome, .skippedDisabled)
        let disabledCount = await disabledProbe.count()
        XCTAssertEqual(disabledCount, 0)

        // 3. Rapid VAD flickers (both identical static screen AND slightly different bytes within 3s flicker window),
        //    text-only turn zero impact, active-turn skip, and in-flight cancellation on turn.start.
        let enabledCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let probe = WarmupRequestProbe()

        actor StreamGate {
            var calls = 0
            private var holdTurn = false
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            func armHold() { holdTurn = true; entered = false }
            func waitEntered() async {
                if entered { return }
                await withCheckedContinuation { enteredWaiter = $0 }
            }
            func release() {
                if let w = releaseWaiter { releaseWaiter = nil; w.resume() }
            }
            func nextID() async -> String {
                calls += 1
                let id = "resp_guard_\(calls)"
                if holdTurn {
                    holdTurn = false
                    entered = true
                    if let w = enteredWaiter { enteredWaiter = nil; w.resume() }
                    await withCheckedContinuation { releaseWaiter = $0 }
                }
                return id
            }
        }
        let streamGate = StreamGate()

        let client = ResponsesClient(
            config: enabledCfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "visual-guards-01",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                let rid = await streamGate.nextID()
                return self.makeRealTurnSSEResponse(responseID: rid)
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            },
            nowProvider: { clock.now() }
        )

        // 3a. Transport-level flicker protection: first warms, repeat same bytes hits `already_warm`,
        //     different bytes 0.5s later hits `flicker_cooldown` (only 1 HTTP request total!).
        let imgA = Data("flicker-frame-A".utf8)
        let imgB = Data("flicker-frame-B".utf8)
        let o1 = await client.prewarmVisualKVCache(jpegData: imgA)
        XCTAssertEqual(o1, .warmed)
        clock.advance(by: 0.4)
        let o2 = await client.prewarmVisualKVCache(jpegData: imgA)
        XCTAssertEqual(o2, .skippedCooldown)
        clock.advance(by: 0.4)
        let o3 = await client.prewarmVisualKVCache(jpegData: imgB)
        XCTAssertEqual(o3, .skippedFlickerCooldown)
        let countAfterFlicker = await probe.count()
        XCTAssertEqual(countAfterFlicker, 1, "Rapid VAD flickers must never spam cloud visual warmup requests")

        // 3b. Slow in-flight visual warmup is cancelled cleanly when turn.start fires without blocking real turn.
        clock.advance(by: 4.0)
        await probe.configure(delayNanoseconds: 500_000_000)
        let slowWarmup = Task {
            await client.prewarmVisualKVCache(jpegData: imgB)
        }
        await probe.waitForStart(expectedCount: 2)
        try await client.sendUserText("立即执行", attachedImages: [ScreenImageAttachment(jpegData: imgB)], triggerResponse: true)
        let slowOutcome = await slowWarmup.value
        XCTAssertEqual(slowOutcome, .cancelled)
        let cancelledTotal = await probe.totalCancelled()
        XCTAssertEqual(cancelledTotal, 1)
        await probe.configure(delayNanoseconds: 0)

        // 3c. DesktopSession: text-only turn triggers 0 visual warmups; active-turn .speechStarted skips warmup;
        //     rapid session-level .speechStarted flickers on static screen warm only once!
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }
        let transport = ResponsesVoiceDirectTransport(
            config: enabledCfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: client
        )
        try await transport.connect()
        let staticFrame = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 110,
            jpegBytes: Data("session-static-frame".utf8),
            capturedAt: clock.now()
        )
        let session = DesktopSession(
            state: state,
            config: enabledCfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in staticFrame },
                frontmostAppProvider: { AppIdentity(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        await session.wireRealtimeEventsForTesting()

        // Text-only turn: zero visual warmups, active turn blocks .speechStarted warmup!
        let warmupsBeforeText = await probe.count()
        await streamGate.armHold()
        session.submitTextPrompt("文字测试")
        await streamGate.waitEntered()

        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_barge_active")
        let directActiveOutcome = await client.prewarmVisualKVCache(jpegData: Data("active-turn-img".utf8))
        XCTAssertEqual(directActiveOutcome, .skippedActiveTurn)
        await streamGate.release()
        let textDone = await waitUntil { !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(textDone)
        let warmupsAfterTextAndActiveBarge = await probe.count()
        XCTAssertEqual(warmupsAfterTextAndActiveBarge, warmupsBeforeText, "Text turns and active-turn barge-ins must trigger 0 visual warmups")

        // Rapid session-level .speechStarted flickers while idle on static screen -> only 1 HTTP warmup!
        clock.advance(by: 5.0)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_flk_1")
        let warmedFlicker1 = await waitUntil {
            await probe.count() == warmupsBeforeText + 1 && session.warmedSpeechStartFrame != nil
        }
        XCTAssertTrue(warmedFlicker1)

        clock.advance(by: 0.3)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_flk_2")
        clock.advance(by: 0.3)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_flk_3")
        try? await Task.sleep(nanoseconds: 60_000_000)
        let finalWarmupCount = await probe.count()
        XCTAssertEqual(finalWarmupCount, warmupsBeforeText + 1, "Rapid idle VAD flickers on static screen must reuse existing warmed frame without spamming")

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let skippedReasons = records
            .filter { ($0["name"] as? String) == "responses.visual_kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertTrue(skippedReasons.contains("disabled"))
        XCTAssertTrue(skippedReasons.contains("already_warm"))
        XCTAssertTrue(skippedReasons.contains("flicker_cooldown"))
        XCTAssertTrue(skippedReasons.contains("active_turn"))
        XCTAssertTrue(skippedReasons.contains("cancelled"))

        let textTurnInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        }
        XCTAssertEqual(textTurnInputs.last?["reused_warmed_screenshot"] as? Bool, false)
    }

    // MARK: - 11. Negative Controls for PR #168 Adversarial Review P1 Edge Cases

    @MainActor
    func testVisualKVWarmupNeverBindsOlderFrameToNewerStreamSequence() async throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(60_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "neg-seq-bind",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_neg_seq_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegOldSeq10 = Data("older-frame-captured-at-seq-10".utf8)
        let jpegNewSeq11 = Data("newer-frame-captured-at-seq-11".utf8)
        let frameOld10 = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 50, jpegBytes: jpegOldSeq10, capturedAt: clock.now())
        let frameNew11 = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 180, jpegBytes: jpegNewSeq11, capturedAt: clock.now())

        let liveSample = LockedBox<ScreenCaptureManager.StreamThumbnailSample?>(
            ScreenCaptureManager.StreamThumbnailSample(sequence: 10, displayID: 101, timestamp: clock.now(), thumbnail: frameOld10.thumbnail)
        )
        let captureStep = LockedBox(0)

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    let step = captureStep.value
                    captureStep.value = step + 1
                    if step == 0 {
                        // Simulate a newer SCStream frame (seq 11) arriving WHILE captureFrame returns the older seq-10 image.
                        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                            sequence: 11,
                            displayID: 101,
                            timestamp: clock.now(),
                            thumbnail: frameNew11.thumbnail
                        )
                        return frameOld10
                    }
                    if step == 2 {
                        // Subcase B (cold start): pre-capture sample was nil, seq 20 appears mid-capture.
                        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                            sequence: 20,
                            displayID: 101,
                            timestamp: clock.now(),
                            thumbnail: frameOld10.thumbnail
                        )
                        return frameOld10
                    }
                    return frameNew11
                },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in liveSample.value }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        // Subcase A: Sequence advanced mid-capture (10 -> 11) -> older frame MUST NOT be bound to seq 11!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_seq_race")
        let onsetDone = await waitUntil { session.prewarmedFrame != nil }
        XCTAssertTrue(onsetDone)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(session.warmedSpeechStartFrame, "Mid-capture sequence advance must refuse binding older frame to newer sequence")
        let warmupsAfterSeqRace = await warmupProbe.count()
        XCTAssertEqual(warmupsAfterSeqRace, 0)

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_seq_race")
        session.dispatchEventForTesting(.userTranscript("点发送", isFinal: true), telemetryUtteranceID: "u_seq_race")
        let t1Done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t1Done)
        let bodies1 = await realWire.snapshot()
        let img1 = try XCTUnwrap(((bodies1[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img1["image_url"] as? String, "data:image/jpeg;base64,\(jpegNewSeq11.base64EncodedString())")

        // Subcase B: Cold start (pre-capture sample == nil, post-capture seq 20 appears during capture):
        // warmedSpeechStartFrame.streamSequence MUST remain nil so turn.start forces fresh verification
        // instead of treating post-capture seq 20 as proof of stasis!
        clock.advance(by: 5.0)
        liveSample.value = nil
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_seq_cold")
        let coldWarmed = await waitUntil { await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(coldWarmed)
        XCTAssertNil(session.warmedSpeechStartFrame?.streamSequence, "Post-capture sequence must never bind when pre-capture sample was nil")

        // Even though liveSample still reads seq 20, turn.start must capture fresh (frameNew11) and reject stale frameOld10!
        clock.advance(by: 0.5)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_seq_cold")
        session.dispatchEventForTesting(.userTranscript("确认内容", isFinal: true), telemetryUtteranceID: "u_seq_cold")
        let t2Done = await waitUntil { await realWire.snapshot().count == 2 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t2Done)
        let bodies2 = await realWire.snapshot()
        let img2 = try XCTUnwrap(((bodies2[1]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img2["image_url"] as? String, "data:image/jpeg;base64,\(jpegNewSeq11.base64EncodedString())")
    }

    @MainActor
    func testVisualKVWarmupRejectsSmallUIChangeBelowThumbnailMADThreshold() async throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(70_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "neg-small-ui-diff",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_neg_badge_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegBase = Data("base-screen-without-badge".utf8)
        let jpegWithSmallBadge = Data("fresh-screen-with-12x12-badge".utf8)
        let frameBase = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 90,
            badgeRect: nil,
            jpegBytes: jpegBase,
            capturedAt: clock.now()
        )
        // Small 12x12 badge painted on the 1280x720 CGImage while keeping coarse 32x20 luma MAD == 0.0 (< 2.0)!
        let frameSmallBadge = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 90,
            badgeRect: CGRect(x: 420, y: 240, width: 12, height: 12),
            jpegBytes: jpegWithSmallBadge,
            capturedAt: clock.now() + 0.8
        )
        XCTAssertLessThan(
            ScreenCaptureManager.thumbnailMaxBlockMAD(frameBase.thumbnail, frameSmallBadge.thumbnail),
            WarmedSpeechStartFrame.staticFrameMaxBlockMADThreshold
        )
        let warmedUnit = WarmedSpeechStartFrame(
            frame: frameBase,
            onsetActiveDisplayID: 101,
            onsetFrontmostPID: 7001,
            onsetFrontmostWindowID: 8001,
            streamSequence: 10,
            capturedAt: clock.now()
        )
        XCTAssertFalse(
            warmedUnit.matchesUnchangedFrame(frameSmallBadge),
            "Small UI edit (12x12 badge) below coarse thumbnail MAD threshold MUST fail pixel equality"
        )

        let activeFrame = LockedBox(frameBase)
        let liveSample = LockedBox<ScreenCaptureManager.StreamThumbnailSample?>(
            ScreenCaptureManager.StreamThumbnailSample(sequence: 10, displayID: 101, timestamp: clock.now(), thumbnail: frameBase.thumbnail)
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in activeFrame.value },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in liveSample.value }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_badge")
        let warmed = await waitUntil { await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed)

        // WindowServer emits sequence 11 with a tiny 12x12 badge whose coarse 32x20 luma MAD is still 0.0 < 2.0.
        clock.advance(by: 0.8)
        activeFrame.value = frameSmallBadge
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
            sequence: 11,
            displayID: 101,
            timestamp: clock.now(),
            thumbnail: frameSmallBadge.thumbnail
        )

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_badge")
        session.dispatchEventForTesting(.userTranscript("点红点", isFinal: true), telemetryUtteranceID: "u_badge")
        let done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(done)

        let bodies = await realWire.snapshot()
        let img = try XCTUnwrap(((bodies[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(
            img["image_url"] as? String,
            "data:image/jpeg;base64,\(jpegWithSmallBadge.base64EncodedString())",
            "Stale warmed JPEG must NEVER overwrite a fresh screenshot with a small UI change"
        )

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let turnInput = try XCTUnwrap(records.first {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        })
        XCTAssertEqual(turnInput["reused_warmed_screenshot"] as? Bool, false)
    }

    @MainActor
    func testVisualKVWarmupAndPrewarmedFallbackNeverBypassTTLOrFreshCaptureWhenStreamSampleNil() async throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(80_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "neg-nil-stream-ttl",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_neg_nil_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegWarm = Data("warmed-no-stream-frame".utf8)
        let jpegChanged = Data("fresh-changed-no-stream-frame".utf8)
        let jpegExpiredIdentical = Data("fresh-after-ttl-identical-pixels".utf8)
        let frameWarm = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 70, jpegBytes: jpegWarm, capturedAt: clock.now())
        let activeFrame = LockedBox(frameWarm)
        let captureCount = LockedBox(0)

        // Intentionally do NOT install liveStreamThumbnailSampleProvider (streamSample == nil).
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    captureCount.value += 1
                    return activeFrame.value
                },
                frontmostAppProvider: { AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        // Subcase A: streamSample == nil within TTL -> MUST still perform fresh capture and reject changed pixels!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_nil_1")
        let warmed1 = await waitUntil { await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed1)
        XCTAssertEqual(captureCount.value, 1)

        clock.advance(by: 1.0)
        activeFrame.value = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 70, badgeRect: CGRect(x: 10, y: 10, width: 20, height: 20), jpegBytes: jpegChanged, capturedAt: clock.now())
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_nil_1")
        session.dispatchEventForTesting(.userTranscript("打开页面", isFinal: true), telemetryUtteranceID: "u_nil_1")
        let t1Done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t1Done)
        XCTAssertEqual(captureCount.value, 2, "streamSample == nil MUST trigger fresh capture verification rather than blind direct reuse")
        let bodies1 = await realWire.snapshot()
        let img1 = try XCTUnwrap(((bodies1[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img1["image_url"] as? String, "data:image/jpeg;base64,\(jpegChanged.base64EncodedString())")

        // Subcase B: prewarmedFrame fallback (visual warmup disabled / nil) with streamSample == nil and expired TTL (> 8s):
        // MUST enforce TTL and capture fresh instead of reusing expired prewarmedFrame!
        let (state2, cleanup2) = try makeIsolatedAppState()
        defer { cleanup2() }
        let disabledCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "0",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let wire2 = WireBodyCapture()
        let client2 = ResponsesClient(
            config: disabledCfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "neg-prewarmed-ttl",
            telemetry: TelemetryLogger(config: disabledCfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await wire2.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_neg_fb_1")
            }
        )
        let frameOldFallback = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 70, jpegBytes: jpegWarm, capturedAt: clock.now())
        let fallbackBox = LockedBox(frameOldFallback)
        let fallbackCaptures = LockedBox(0)
        let session2 = DesktopSession(
            state: state2,
            config: disabledCfg,
            realtime: client2,
            telemetry: TelemetryLogger(config: disabledCfg, enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    fallbackCaptures.value += 1
                    return fallbackBox.value
                },
                frontmostAppProvider: { AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session2.activeDisplayIDProviderForTesting = { 101 }
        session2.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session2.wallClockNowProvider = { clock.now() }
        await session2.wireRealtimeEventsForTesting()
        state2.isVoiceActive = true

        session2.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_fb_ttl")
        let fbOnset = await waitUntil { session2.prewarmedFrame != nil }
        XCTAssertTrue(fbOnset)
        XCTAssertNil(session2.warmedSpeechStartFrame)
        XCTAssertEqual(fallbackCaptures.value, 1)

        // Advance past 8s TTL with streamSample == nil; fallback MUST NOT bypass TTL!
        clock.advance(by: 9.0)
        fallbackBox.value = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 70, jpegBytes: jpegExpiredIdentical, capturedAt: clock.now())
        session2.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_fb_ttl")
        session2.dispatchEventForTesting(.userTranscript("刷新", isFinal: true), telemetryUtteranceID: "u_fb_ttl")
        let t2Done = await waitUntil { await wire2.snapshot().count == 1 && !session2.isCommandRunnerActive && state2.phase == .listening }
        XCTAssertTrue(t2Done)
        XCTAssertEqual(fallbackCaptures.value, 2, "Expired prewarmedFrame fallback must enforce TTL and capture fresh even when streamSample == nil")
        let bodies2 = await wire2.snapshot()
        let img2 = try XCTUnwrap(((bodies2[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(img2["image_url"] as? String, "data:image/jpeg;base64,\(jpegExpiredIdentical.base64EncodedString())")

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let turnInputs = records.filter {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        }
        XCTAssertEqual(turnInputs.first?["reused_warmed_screenshot"] as? Bool, false)
    }

    // MARK: - 12. Field Regression: Breath Pause Between Clauses (`u001` -> `u002`) Must Preserve In-Flight Visual Warmup

    @MainActor
    func testVisualKVWarmupSurvivesBreathPauseSpeculativeCancelAndFollowUpSpeechStartedForTurn1Reuse() async throws {
        actor WarmupPauseGate {
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Error>?
            private var cancelled = 0
            private var requests: [URLRequest] = []

            func handle(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
                requests.append(request)
                entered = true
                if let w = enteredWaiter { enteredWaiter = nil; w.resume() }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        releaseWaiter = cont
                    }
                } onCancel: {
                    Task { await self.markCancelled() }
                }
                return (
                    WarmupRequestProbe.makeSuccessJSON(
                        responseID: "resp_breath_warm_1",
                        inputTokens: 5_219,
                        cachedTokens: 4_057,
                        outputTokens: 1
                    ),
                    200
                )
            }

            private func markCancelled() {
                cancelled += 1
                if let w = releaseWaiter {
                    releaseWaiter = nil
                    w.resume(throwing: CancellationError())
                }
            }

            func waitEntered() async {
                if entered { return }
                await withCheckedContinuation { enteredWaiter = $0 }
            }

            func release() {
                if let w = releaseWaiter {
                    releaseWaiter = nil
                    w.resume()
                }
            }

            func requestCount() -> Int { requests.count }
            func cancelCount() -> Int { cancelled }
            func firstDecodedBody() throws -> [String: Any] {
                let body = try XCTUnwrap(requests.first?.httpBody)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: body, options: []) as? [String: Any])
            }
        }

        actor StreamRecorder {
            var bodies: [[String: Any]] = []
            func record(_ req: URLRequest) throws -> Int {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
                return bodies.count
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        // Enable speculative partial ASR to reproduce the exact field sequence:
        // u001 speech_started -> u001 speech_stopped (launches speculative!) -> 80ms breath -> u002 speech_started (cancels speculative!) -> Turn 1!
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupGate = WarmupPauseGate()
        let streamRecorder = StreamRecorder()
        let clock = WarmupFakeClock(90_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "breath-pause-01",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                let idx = try await streamRecorder.record(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_breath_stream_\(idx)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupGate.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegStatic = Data("breath-pause-static-desktop-jpeg".utf8)
        let staticFrame = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 85,
            jpegBytes: jpegStatic,
            capturedAt: clock.now()
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in staticFrame },
                frontmostAppProvider: { AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in
            ScreenCaptureManager.StreamThumbnailSample(
                sequence: 42,
                displayID: 101,
                timestamp: clock.now(),
                thumbnail: staticFrame.thumbnail
            )
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        // 1. t=0.00s: u001 speech_started fires visual_kv_warmup (still in flight to Azure!).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u001")
        await warmupGate.waitEntered()
        XCTAssertNotNil(session.inFlightVisualWarmupFrame)

        // 2. t=1.05s: short breath pause -> u001 partial + speech_stopped (triggers speculative attempt!),
        //    followed by speechDiscarded / empty completion: MUST NOT cancel in-flight visual warmup!
        clock.advance(by: 1.05)
        session.dispatchEventForTesting(.userTranscript("帮我打开", isFinal: false), telemetryUtteranceID: "u001")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u001")
        try? await Task.sleep(nanoseconds: 40_000_000)

        // 3. t=1.13s (+80ms): u002 speech_started cancels u001's speculative turn and captures static desktop:
        //    MUST coalesce seamlessly onto u001's in-flight visual warmup without cancelling or hitting flicker_cooldown!
        clock.advance(by: 0.08)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u002")
        try? await Task.sleep(nanoseconds: 50_000_000)
        let cancelsDuringBreath = await warmupGate.cancelCount()
        let requestsDuringBreath = await warmupGate.requestCount()
        XCTAssertEqual(cancelsDuringBreath, 0, "Breath pause + speculative cancel + u002 speech_started must NEVER cancel in-flight visual KV warmup")
        XCTAssertEqual(requestsDuringBreath, 1, "u002 on static desktop must coalesce onto u001's in-flight visual warmup")

        // 4. t=1.20s: u001's visual KV warmup finishes cleanly and promotes warmedSpeechStartFrame!
        clock.advance(by: 0.07)
        await warmupGate.release()
        let promoted = await waitUntil { session.warmedSpeechStartFrame?.jpegData == jpegStatic }
        XCTAssertTrue(promoted, "In-flight visual warmup must promote warmedSpeechStartFrame cleanly across u001 -> u002")

        // 5. t=2.50s: u002 finishes and Turn 1 starts -> MUST reuse exact warmed JPEG bytes (`reused_warmed_screenshot: true`)!
        clock.advance(by: 1.30)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u002")
        session.dispatchEventForTesting(.userTranscript("帮我打开 Teams 看看消息", isFinal: true), telemetryUtteranceID: "u002")
        let turn1Done = await waitUntil {
            guard !session.isCommandRunnerActive && state.phase == .listening else { return false }
            let bodies = await streamRecorder.snapshot()
            return bodies.contains { body in
                let text = (((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.last?["text"] as? String) ?? ""
                return text.contains("帮我打开 Teams 看看消息")
            }
        }
        XCTAssertTrue(turn1Done)

        let warmedBody = try await warmupGate.firstDecodedBody()
        let realBodies = await streamRecorder.snapshot()
        let turn1Body = try XCTUnwrap(realBodies.last { body in
            let text = (((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.last?["text"] as? String) ?? ""
            return text.contains("帮我打开 Teams 看看消息")
        })
        let warmImg = try XCTUnwrap(((warmedBody["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        let turn1Img = try XCTUnwrap(((turn1Body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(try canonicalJSON(warmImg), try canonicalJSON(turn1Img))

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let turnInput = try XCTUnwrap(records.last {
            ($0["name"] as? String) == "ws.event" && ($0["event_type"] as? String) == "turn.input"
        })
        XCTAssertEqual(turnInput["reused_warmed_screenshot"] as? Bool, true)
        let visualEvents = records.filter { ($0["name"] as? String) == "responses.visual_kv_warmup_done" }
        XCTAssertFalse(visualEvents.contains { ($0["skipped_reason"] as? String) == "cancelled" })
        XCTAssertFalse(visualEvents.contains { ($0["skipped_reason"] as? String) == "flicker_cooldown" })
        XCTAssertTrue(visualEvents.contains { ($0["status_code"] as? Int) == 200 })

        // 6. Cancelled warmup must NEVER arm flicker_cooldown for a subsequent warmup 80ms later.
        let cancelProbe = WarmupRequestProbe()
        await cancelProbe.configure(delayNanoseconds: 500_000_000)
        let cancelClient = ResponsesClient(
            config: cfg,
            instructions: "CANCEL_NO_COOLDOWN",
            telemetry: telemetry,
            kvWarmupExecutorOverride: { req in try await cancelProbe.handle(req) },
            nowProvider: { clock.now() }
        )
        let cancelledTask = Task {
            await cancelClient.prewarmVisualKVCache(jpegData: Data("cancelled-frame-1".utf8))
        }
        await cancelProbe.waitForStart(expectedCount: 1)
        await cancelClient.cancelVisualKVWarmup()
        let cancelledResult = await cancelledTask.value
        XCTAssertEqual(cancelledResult, .cancelled)

        // 80ms later with a different frame: MUST warm cleanly (NOT skippedFlickerCooldown!).
        clock.advance(by: 0.08)
        await cancelProbe.configure(delayNanoseconds: 0)
        let retryOutcome = await cancelClient.prewarmVisualKVCache(jpegData: Data("retry-frame-2".utf8))
        XCTAssertEqual(retryOutcome, .warmed, "A cancelled warmup must never arm flicker_cooldown")
    }

    @MainActor
    func testVisualKVWarmupProceedsWithNilStreamSequenceOnMicroFlickerAndSkipsGenuineMotion() async throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let eventsURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let warmupProbe = WarmupRequestProbe()
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(90_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "micro-flicker-warmup",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_mf_\(await realWire.snapshot().count)")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        // Base 32x20 luma thumbnail (uniform 80) + tiny menu-bar/cursor micro-flicker (1 tile nudged
        // by +3 luma -> maxBlockMAD = 3.0 <= 4.0, globalMAD = 0.075 <= 1.5).
        let baseThumb = [UInt8](repeating: 80, count: 32 * 20)
        let microFlickerThumb: [UInt8] = {
            var buf = baseThumb
            for y in 0..<4 {
                for x in 28..<32 {
                    buf[y * 32 + x] = 83
                }
            }
            return buf
        }()
        XCTAssertLessThanOrEqual(
            ScreenCaptureManager.thumbnailMAD(baseThumb, microFlickerThumb),
            WarmedSpeechStartFrame.microFlickerMaxGlobalMAD
        )
        XCTAssertLessThanOrEqual(
            ScreenCaptureManager.thumbnailMaxBlockMAD(baseThumb, microFlickerThumb),
            WarmedSpeechStartFrame.microFlickerMaxBlockMAD
        )
        XCTAssertTrue(WarmedSpeechStartFrame.isMicroFlickerStatic(baseThumb, microFlickerThumb))

        // Genuine localized motion (1 tile jumps +24 -> maxBlockMAD = 24.0 > 4.0) MUST NOT be static!
        let genuineMotionThumb: [UInt8] = {
            var buf = baseThumb
            for y in 8..<12 {
                for x in 8..<12 {
                    buf[y * 32 + x] = 104
                }
            }
            return buf
        }()
        XCTAssertFalse(WarmedSpeechStartFrame.isMicroFlickerStatic(baseThumb, genuineMotionThumb))

        let jpegWarmed = Data("warmed-micro-flicker-static-bytes".utf8)
        let jpegFreshIdenticalPixels = Data("fresh-reencoded-identical-pixels-bytes".utf8)
        let jpegFreshChangedBadge = Data("fresh-with-real-ui-badge-change".utf8)
        let frameWarmed = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 80, jpegBytes: jpegWarmed, capturedAt: clock.now())
        let frameFreshSamePixels = try makeSyntheticVisualFrame(displayID: 101, lumaFill: 80, jpegBytes: jpegFreshIdenticalPixels, capturedAt: clock.now() + 0.5)
        let frameFreshChangedBadge = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 80,
            badgeRect: CGRect(x: 300, y: 200, width: 16, height: 16),
            jpegBytes: jpegFreshChangedBadge,
            capturedAt: clock.now() + 0.5
        )

        enum CaptureMode {
            case microFlickerReuseSamePixels
            case microFlickerRejectChangedBadge
            case genuineMotionSkipsWarmup
        }
        let mode = LockedBox<CaptureMode>(.microFlickerReuseSamePixels)
        let captureCalls = LockedBox<Int>(0)
        let liveSample = LockedBox<ScreenCaptureManager.StreamThumbnailSample?>(
            ScreenCaptureManager.StreamThumbnailSample(sequence: 10, displayID: 101, timestamp: clock.now(), thumbnail: baseThumb)
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    let n = captureCalls.value
                    captureCalls.value = n + 1
                    switch mode.value {
                    case .microFlickerReuseSamePixels:
                        if n == 0 {
                            // Menu-bar recording indicator advances SCStream sequence 10 -> 11 mid-capture!
                            liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                                sequence: 11,
                                displayID: 101,
                                timestamp: clock.now(),
                                thumbnail: microFlickerThumb
                            )
                            return frameWarmed
                        }
                        return frameFreshSamePixels
                    case .microFlickerRejectChangedBadge:
                        if n == 2 {
                            liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                                sequence: 21,
                                displayID: 101,
                                timestamp: clock.now(),
                                thumbnail: microFlickerThumb
                            )
                            return frameWarmed
                        }
                        return frameFreshChangedBadge
                    case .genuineMotionSkipsWarmup:
                        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                            sequence: 31,
                            displayID: 101,
                            timestamp: clock.now(),
                            thumbnail: genuineMotionThumb
                        )
                        return frameWarmed
                    }
                },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in liveSample.value }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        // Subcase 1: Tiny menu-bar micro-flicker advances sequence 10 -> 11 -> warmup PROCEEDS with
        // `streamSequence == nil`, and turn.start verifies full-res `pixelHashHex` on fresh capture
        // and reuses the exact warmed JPEG bytes!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mf_1")
        let warmed1 = await waitUntil { await warmupProbe.count() == 1 && session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed1, "Micro-flicker sequence advance (MAD <= 1.5, maxBlock <= 4.0) must NOT skip visual KV warmup")
        XCTAssertNil(
            session.warmedSpeechStartFrame?.streamSequence,
            "Must keep streamSequence == nil so older frame is NEVER bound to newer seq 11"
        )

        clock.advance(by: 0.4)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_mf_1")
        session.dispatchEventForTesting(.userTranscript("打开会议", isFinal: true), telemetryUtteranceID: "u_mf_1")
        let t1Done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t1Done)
        XCTAssertEqual(captureCalls.value, 2, "streamSequence == nil must verify via fresh capture")
        let bodies1 = await realWire.snapshot()
        let img1 = try XCTUnwrap(((bodies1[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(
            img1["image_url"] as? String,
            "data:image/jpeg;base64,\(jpegWarmed.base64EncodedString())",
            "Identical full-resolution pixelHashHex must substitute exact warmed JPEG bytes for KV hit"
        )

        // Subcase 2: Micro-flicker warmed with `streamSequence == nil`, then real UI badge appears before
        // turn.start -> fresh full-res `pixelHashHex` mismatch MUST reject warmed JPEG (0% stale reuse)!
        clock.advance(by: 5.0)
        mode.value = .microFlickerRejectChangedBadge
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 20, displayID: 101, timestamp: clock.now(), thumbnail: baseThumb)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mf_2")
        let warmed2 = await waitUntil { session.warmedSpeechStartFrame != nil }
        XCTAssertTrue(warmed2)
        XCTAssertNil(session.warmedSpeechStartFrame?.streamSequence)

        clock.advance(by: 0.4)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_mf_2")
        session.dispatchEventForTesting(.userTranscript("点通知", isFinal: true), telemetryUtteranceID: "u_mf_2")
        let t2Done = await waitUntil { await realWire.snapshot().count == 2 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(t2Done)
        let bodies2 = await realWire.snapshot()
        let img2 = try XCTUnwrap(((bodies2[1]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(
            img2["image_url"] as? String,
            "data:image/jpeg;base64,\(jpegFreshChangedBadge.base64EncodedString())",
            "Full-res pixelHashHex check must reject warmed JPEG when any UI badge changed"
        )

        // Subcase 3 (Negative control): Genuine localized motion (maxBlockMAD = 24.0 > 4.0) STILL skips `screen_moving`!
        clock.advance(by: 5.0)
        mode.value = .genuineMotionSkipsWarmup
        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(sequence: 30, displayID: 101, timestamp: clock.now(), thumbnail: baseThumb)
        let warmupsBeforeMotion = await warmupProbe.count()
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mf_3")
        let motionCaptured = await waitUntil { session.prewarmedFrame != nil }
        XCTAssertTrue(motionCaptured)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let warmupsAfterMotion = await warmupProbe.count()
        XCTAssertEqual(warmupsAfterMotion, warmupsBeforeMotion, "Genuine motion (maxBlockMAD > 4.0) must still skip warmup")
        XCTAssertNil(session.warmedSpeechStartFrame)

        telemetry.flush()
        let records = try readTelemetryRecords(from: eventsURL)
        let skippedReasons = records
            .filter { ($0["name"] as? String) == "responses.visual_kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertTrue(skippedReasons.contains("screen_moving"))
    }

    @MainActor
    func testInFlightMicroFlickerWarmupWithNilSequenceNeverFallsBackToThumbnailMADForPrewarmedReuse() async throws {
        // Negative control P1 #3 (`DesktopSession.swift:7805`):
        // When a micro-flicker visual KV warmup (`streamSequence == nil`) is still IN-FLIGHT
        // (`warmedSpeechStartFrame == nil`, `inFlightVisualWarmupFrame != nil`), `turn.start`
        // MUST NOT fall back to `thumbnailMaxBlockMAD == 0.0` on `prewarmedFrame` and substitute
        // stale JPEG bytes when a small 12x12 UI badge appeared at seq 11!
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ value: T) { self.storage = value }
            var value: T {
                get { lock.lock(); defer { lock.unlock() }; return storage }
                set { lock.lock(); storage = newValue; lock.unlock() }
            }
        }

        actor WireBodyCapture {
            var bodies: [[String: Any]] = []
            func append(_ req: URLRequest) throws {
                let data = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
                bodies.append(obj)
            }
            func snapshot() -> [[String: Any]] { bodies }
        }

        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_VISUAL_KV_WARMUP": "1",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)
        let warmupProbe = WarmupRequestProbe()
        // Hold the visual KV warmup HTTP request in-flight so `warmedSpeechStartFrame` stays nil when turn.start fires!
        await warmupProbe.configure(delayNanoseconds: 500_000_000)
        let realWire = WireBodyCapture()
        let clock = WarmupFakeClock(95_000.0)

        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "neg-inflight-microflicker-mad",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { req in
                try await realWire.append(req)
                return self.makeRealTurnSSEResponse(responseID: "resp_inflight_mf_1")
            },
            kvWarmupExecutorOverride: { req in
                try await warmupProbe.handle(req)
            },
            nowProvider: { clock.now() }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: WarmupMockTranscriptionTransport(),
            responsesClient: responsesClient
        )
        try await transport.connect()

        let jpegOldSeq10 = Data("stale-seq10-before-small-badge".utf8)
        let jpegFreshSeq11Badge = Data("fresh-seq11-with-small-12x12-badge".utf8)
        let frameOldSeq10 = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 80,
            badgeRect: nil,
            jpegBytes: jpegOldSeq10,
            capturedAt: clock.now()
        )
        // Small 12x12 badge on full-res CGImage whose coarse 32x20 luma thumbnail is STILL identical (MAD == 0.0)!
        let frameFreshSeq11Badge = try makeSyntheticVisualFrame(
            displayID: 101,
            lumaFill: 80,
            badgeRect: CGRect(x: 420, y: 240, width: 12, height: 12),
            jpegBytes: jpegFreshSeq11Badge,
            capturedAt: clock.now() + 0.2
        )
        XCTAssertEqual(
            ScreenCaptureManager.thumbnailMaxBlockMAD(frameOldSeq10.thumbnail, frameFreshSeq11Badge.thumbnail),
            0.0,
            "Precondition: coarse 32x20 luma MAD must be 0.0 despite full-resolution 12x12 badge edit"
        )

        let captureCount = LockedBox<Int>(0)
        let liveSample = LockedBox<ScreenCaptureManager.StreamThumbnailSample?>(
            ScreenCaptureManager.StreamThumbnailSample(
                sequence: 10,
                displayID: 101,
                timestamp: clock.now(),
                thumbnail: frameOldSeq10.thumbnail
            )
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    let n = captureCount.value
                    captureCount.value = n + 1
                    if n == 0 {
                        // SCStream advances 10 -> 11 mid-capture with 0.0 coarse thumbnail MAD (12x12 badge!).
                        liveSample.value = ScreenCaptureManager.StreamThumbnailSample(
                            sequence: 11,
                            displayID: 101,
                            timestamp: clock.now(),
                            thumbnail: frameFreshSeq11Badge.thumbnail
                        )
                        return frameOldSeq10
                    }
                    return frameFreshSeq11Badge
                },
                frontmostAppProvider: { AppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 7001) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 101 }
        session.frontmostWindowIDProviderForTesting = { _ in 8001 }
        session.wallClockNowProvider = { clock.now() }
        session.liveStreamThumbnailSampleProvider = { _ in liveSample.value }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_inflight_mf")
        await warmupProbe.waitForStart(expectedCount: 1)
        XCTAssertNil(session.warmedSpeechStartFrame, "Warmup must still be in-flight")
        XCTAssertNotNil(session.inFlightVisualWarmupFrame)
        XCTAssertNil(session.inFlightVisualWarmupFrame?.streamSequence, "Micro-flicker warmup must have streamSequence == nil")

        // Trigger turn.start while micro-flicker warmup is still in-flight:
        // MUST NOT fall back to thumbnail MAD == 0.0 on prewarmedFrame — MUST capture fresh and send badge frame!
        clock.advance(by: 0.2)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_inflight_mf")
        session.dispatchEventForTesting(.userTranscript("点小红点", isFinal: true), telemetryUtteranceID: "u_inflight_mf")
        let done = await waitUntil { await realWire.snapshot().count == 1 && !session.isCommandRunnerActive && state.phase == .listening }
        XCTAssertTrue(done)

        XCTAssertEqual(captureCount.value, 2, "In-flight nil-sequence warmup must force fresh capture instead of thumbnail MAD reuse")
        let bodies = await realWire.snapshot()
        let img = try XCTUnwrap(((bodies[0]["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(
            img["image_url"] as? String,
            "data:image/jpeg;base64,\(jpegFreshSeq11Badge.base64EncodedString())",
            "Must send the fresh full-resolution badge frame, never stale seq-10 JPEG bytes via thumbnail MAD"
        )
    }

    // MARK: - 12. `SKYDIVE_REPLY_ACTION_ORDER` Prefix Parity Across Real Turn, KV Warmup & Visual KV Warmup

    func testReplyBeforeActionFlagMaintainsExactInstructionsAndWarmupPrefixParity() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-azure-key",
            "SKYDIVE_REPLY_ACTION_ORDER": "reply_before_action"
        ])
        XCTAssertEqual(cfg.replyActionOrder, .replyBeforeAction)

        let memory = "- Always prefer concise notes."
        let client = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            reasoningEffort: .none,
            sessionID: "reply-order-parity-01",
            telemetry: TelemetryLogger(enabledOverride: false),
            memorySnapshot: memory
        )

        // Initial instructions before geometry sync already honor `reply_before_action`
        let initialSnapshot = await client.conversationSnapshot()
        XCTAssertTrue(initialSnapshot.instructions.contains("- Brief progress narration: put any brief natural-language progress narration"))
        XCTAssertTrue(initialSnapshot.instructions.contains("Opening the app.\nmove 312,571\nclick"))
        XCTAssertFalse(initialSnapshot.instructions.contains("- Action-first & brief progress narration:"))

        // Sync realistic non-1.0 ptScale display geometry (1280x720 picture -> 2560x1440 screen, ppp = 2.0)
        _ = await client.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )

        let expectedInstructions = ResponsesVoiceDirectTransport.makeSystemInstructions(
            config: cfg,
            cursorSpeedPreset: .balanced,
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            memorySnapshot: memory
        )

        let realPayload = try await client.buildRequestPayload()
        let kvWarmupPayload = await client.buildKVWarmupRequestPayload()
        let visualWarmupPayload = await client.buildVisualKVWarmupRequestPayload(jpegData: Data("parity-jpeg".utf8))

        let realInstructions = try XCTUnwrap(realPayload["instructions"] as? String)
        let kvInstructions = try XCTUnwrap(kvWarmupPayload["instructions"] as? String)
        let visualInstructions = try XCTUnwrap(visualWarmupPayload["instructions"] as? String)

        XCTAssertEqual(realInstructions, expectedInstructions)
        XCTAssertEqual(kvInstructions, realInstructions, "Tier-1 KV warmup instructions must match real turn byte-for-byte")
        XCTAssertEqual(visualInstructions, realInstructions, "Visual KV warmup instructions must match real turn byte-for-byte")
        XCTAssertTrue(realInstructions.contains("- Brief progress narration: put any brief natural-language progress narration"))
        XCTAssertTrue(realInstructions.contains("Opening the app.\nmove 312,571\nclick"))
        XCTAssertTrue(realInstructions.contains("Dock-first app launch:"))
        XCTAssertTrue(realInstructions.contains("emit ONE `ink text1` command for BOTH single-line and multi-line visual answers"))

        // Verify `resetConversation` with refreshed memory snapshot preserves `reply_before_action`
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-reply-order-vfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let vfs = VFSMemoryStore(rootDirectory: tmpDir)
        let clientWithVFS = ResponsesClient(
            config: cfg,
            model: "gpt-4.1",
            sessionID: "reply-order-vfs-01",
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: vfs
        )
        _ = await clientWithVFS.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .fast
        )
        try "Updated preference: dark mode.".write(
            to: tmpDir.appendingPathComponent("preferences.md"),
            atomically: true,
            encoding: .utf8
        )
        await clientWithVFS.resetConversation(rotateCacheKey: false)
        let refreshedSnapshot = await clientWithVFS.conversationSnapshot()
        XCTAssertTrue(refreshedSnapshot.instructions.contains("Updated preference: dark mode."))
        XCTAssertTrue(refreshedSnapshot.instructions.contains("- Brief progress narration: put any brief natural-language progress narration"))
        XCTAssertFalse(refreshedSnapshot.instructions.contains("- Action-first & brief progress narration:"))
    }
}
