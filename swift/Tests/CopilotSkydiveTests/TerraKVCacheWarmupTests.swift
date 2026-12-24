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
        eventHandler?(.connected(model: "mai-transcribe-2-streaming"))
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

// MARK: - TerraKVCacheWarmupTests

final class TerraKVCacheWarmupTests: XCTestCase {

    private func makeTelemetryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("terra-kv-warmup-\(UUID().uuidString).jsonl")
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

    private func makeRealTurnSSEResponse(responseID: String, text: String = "ok\nstop\n") -> TerraHTTPStreamResponse {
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
        return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-azure-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let clock = WarmupFakeClock(5_000.0)

        let client = TerraResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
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
            "https://voice-live-tip-resource.openai.azure.com/openai/v1/responses"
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

        // Verify frozen memory snapshot & synced picture geometry are present in the warmed instructions.
        let warmedInstructions = try XCTUnwrap(warmupPayload["instructions"] as? String)
        XCTAssertTrue(warmedInstructions.contains("1280x720"))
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

        // Verify `terra.kv_warmup_done` telemetry event.
        let records = try readTelemetryRecords(from: eventsURL)
        let warmupEvents = records.filter { ($0["name"] as? String) == "terra.kv_warmup_done" }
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let probe = WarmupRequestProbe()
        let eventRecorder = WarmupEventRecorder()

        let client = TerraResponsesClient(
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let clock = WarmupFakeClock(10_000.0)
        let probe = WarmupRequestProbe()

        let client = TerraResponsesClient(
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

        // 5. Changing instructions via syncPictureGeometry (before any real turn) allows a fresh warmup.
        _ = await client.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )
        await client.prewarmKVCache(maxIdleSeconds: 240)
        httpCount = await probe.count()
        XCTAssertEqual(httpCount, 4, "Changed instructions (new prefix hash) before Turn 1 must trigger fresh warmup")

        // Repeat with unchanged synced geometry skips HTTP.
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
            .filter { ($0["name"] as? String) == "terra.kv_warmup_done" }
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let eventRecorder = WarmupEventRecorder()

        let client = TerraResponsesClient(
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
        let warmupEvents = records.filter { ($0["name"] as? String) == "terra.kv_warmup_done" }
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_KV_WARMUP": "0"
        ])
        let telemetry = TelemetryLogger(config: disabledCfg, enabledOverride: true, eventsFileURL: eventsURL)
        let probe = WarmupRequestProbe()
        let disabledClient = TerraResponsesClient(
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
        let guardedClient = TerraResponsesClient(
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
            .filter { ($0["name"] as? String) == "terra.kv_warmup_done" }
            .compactMap { $0["skipped_reason"] as? String }
        XCTAssertEqual(skipped, ["disabled", "xctest_disabled"])
    }

    // MARK: - 6. TerraVoiceDirectTransport Lifecycle Triggers, Cancellation & Geometry Prediction

    func testTransportConnectSyncGeometryVoiceConnectAndDisconnectCancellation() async throws {
        // Verify pure display geometry prediction matches ScreenCaptureManager + SessionCaptureCoordinator formulas.
        let mbp14 = try XCTUnwrap(TerraVoiceDirectTransport.predictPictureGeometry(
            logicalWidth: 1512,
            logicalHeight: 982,
            backingScale: 2.0,
            captureMaxWidth: 1056
        ))
        XCTAssertEqual(mbp14.width, 1056)
        XCTAssertEqual(mbp14.height, 686)
        XCTAssertEqual(mbp14.displayPointsPerPixel, 1.43, accuracy: 0.001)

        let ext4k = try XCTUnwrap(TerraVoiceDirectTransport.predictPictureGeometry(
            logicalWidth: 2560,
            logicalHeight: 1440,
            backingScale: 2.0,
            captureMaxWidth: 1056
        ))
        XCTAssertEqual(ext4k.width, 1056)
        XCTAssertEqual(ext4k.height, 594)
        XCTAssertEqual(ext4k.displayPointsPerPixel, 2.42, accuracy: 0.001)

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let probe = WarmupRequestProbe()
        let mockSTT = WarmupMockTranscriptionTransport()
        let responses = TerraResponsesClient(
            config: cfg,
            instructions: TerraVoiceDirectTransport.makeSystemInstructions(config: cfg),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                self.makeRealTurnSSEResponse(responseID: "resp_transport_1")
            },
            kvWarmupExecutorOverride: { req in
                try await probe.handle(req)
            }
        )
        let transport = TerraVoiceDirectTransport(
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

        // 3. First syncPictureGeometry changing instructions before Turn 1 triggers 1 fresh warmup.
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 686,
            displayPointsPerPixel: 1.43,
            cursorSpeedPreset: .balanced
        )
        let warmed2 = await waitUntil { await probe.count() == 2 }
        XCTAssertTrue(warmed2, "Changed geometry before Turn 1 must trigger fresh KV warmup for new prefix")

        // Calling syncPictureGeometry again with identical geometry must NOT re-warm.
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 686,
            displayPointsPerPixel: 1.43,
            cursorSpeedPreset: .balanced
        )
        try? await Task.sleep(nanoseconds: 40_000_000)
        count = await probe.count()
        XCTAssertEqual(count, 2)

        // 4. disconnect() cancels an in-flight KV warmup cleanly.
        await probe.configure(delayNanoseconds: 500_000_000)
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1280,
            pictureHeight: 720,
            displayPointsPerPixel: 2.0,
            cursorSpeedPreset: .balanced
        )
        await probe.waitForStart(expectedCount: 3)
        await transport.disconnect()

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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let authGate = AuthPauseGate()
        let headCounter = HeadCounter()
        let probe = WarmupRequestProbe()

        let client = TerraResponsesClient(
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
        let guardedClient = TerraResponsesClient(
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let client = TerraResponsesClient(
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
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let headCounter = HeadCounter()
        let authGate = TurnAuthGate()
        let probe = WarmupRequestProbe()
        let mockSTT = WarmupMockTranscriptionTransport()

        let responses = TerraResponsesClient(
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
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        // 1. Pre-cancelled task at top of prewarmKVCache returns .cancelled with 0 HTTP calls.
        let preCancelledTask = Task<TerraKVWarmupOutcome, Never> {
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
}
