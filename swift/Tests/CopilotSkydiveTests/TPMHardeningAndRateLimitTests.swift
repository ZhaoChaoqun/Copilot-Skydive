import AppKit
import Foundation
import XCTest
import os
@testable import CopilotSkydive

private final class TPMProbe: Sendable {
    struct History {
        var requests: [URLRequest] = []
        var delays: [TimeInterval] = []
        var errors: [String] = []
        var deltas: [String] = []
        var clock: TimeInterval = 100
        var backgroundCalls = 0
    }

    let history = OSAllocatedUnfairLock(initialState: History())
    var snapshot: History { history.withLock { $0 } }

    func record(_ request: URLRequest) -> Int {
        history.withLock {
            $0.requests.append(request)
            return $0.requests.count
        }
    }

    func payload(_ index: Int) throws -> [String: Any] {
        let request = try XCTUnwrap(snapshot.requests.dropFirst(index).first)
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func observe(_ event: RealtimeEvent) {
        history.withLock { trace in
            switch event {
            case .error(let message): trace.errors.append(message)
            case .assistantTextDelta(let text): trace.deltas.append(text)
            default: break
            }
        }
    }

    static let limited = "data: {\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"quota\"}}\n\n"
        + "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"rate_limit_exceeded\"}}}\n\n"

    static func chunk(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\n", with: "\\n")
        return "data: {\"type\":\"response.output_text.delta\",\"delta\":\"\(escaped)\"}\n\n"
    }

    static func response(_ wire: String, status: Int = 200, retryAfter: Double? = nil) -> ResponsesHTTPStreamResponse {
        ResponsesHTTPStreamResponse(statusCode: status, chunks: AsyncThrowingStream { continuation in
            continuation.yield(Data(wire.utf8))
            continuation.finish()
        }, retryAfter: retryAfter)
    }

    static func success(_ index: Int, text: String = "stop\n") -> ResponsesHTTPStreamResponse {
        let wire = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_\(index)\"}}\n\n"
            + chunk(text)
            + "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_\(index)\",\"status\":\"completed\"}}\n\n"
            + "data: [DONE]\n\n"
        return response(wire)
    }
}

final class TPMHardeningAndRateLimitTests: XCTestCase {
    private let config = EnvConfig(values: [
        "AZURE_OPENAI_ENDPOINT": "https://issue60.openai.azure.com",
        "AZURE_OPENAI_API_KEY": "test-key",
        "SKYDIVE_POINTER_MARKER": "0"
    ])

    private func makeClient(
        _ probe: TPMProbe,
        gate: ResponsesRateLimitGate = ResponsesRateLimitGate(),
        config override: EnvConfig? = nil,
        watermark: Int = 12,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        reply: @escaping @Sendable (Int) -> ResponsesHTTPStreamResponse
    ) -> ResponsesClient {
        ResponsesClient(
            config: override ?? config,
            instructions: "Stable instructions",
            imageWatermarkThreshold: watermark,
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in reply(probe.record(request)) },
            kvWarmupExecutorOverride: { request in
                _ = probe.record(request)
                return (Data("{}".utf8), 200)
            },
            rateLimitGate: gate,
            retrySleep: { delay in
                probe.history.withLock { $0.delays.append(delay) }
                try await sleep?(delay)
            }
        )
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testSSEThrottleRetriesOnceThenRollsBackOnlyFailedTurnWithOneError() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate()
        let client = makeClient(probe, gate: gate) { index in
            (2...3).contains(index) ? TPMProbe.response(TPMProbe.limited) : TPMProbe.success(index)
        }
        await client.setEventHandler { probe.observe($0) }
        try await client.sendUserText("original", attachedJPEG: Data([1]))
        let baseline = await client.conversationSnapshot()
        try await client.sendUserText("discard", attachedJPEG: Data([2]))
        let after = await client.conversationSnapshot()
        let rid = await client.currentServerResponseID()
        let synced = await client.currentSyncedItemCount()
        XCTAssertEqual(after, baseline)
        XCTAssertEqual(rid, "resp_1")
        XCTAssertEqual(synced, baseline.items.count)
        XCTAssertTrue(gate.isCoolingDown)
        XCTAssertEqual(probe.snapshot.errors.count, 1)
        XCTAssertEqual(probe.snapshot.delays.count, 1)
        XCTAssertEqual(probe.snapshot.requests.count, 3)
        XCTAssertEqual(probe.snapshot.requests[1].httpBody, probe.snapshot.requests[2].httpBody)
        try await client.sendUserText("next")
        let payload = try probe.payload(3)
        XCTAssertEqual(payload["previous_response_id"] as? String, "resp_1")
        XCTAssertEqual(payload["prompt_cache_key"] as? String, baseline.promptCacheKey)
        XCTAssertEqual((payload["input"] as? [Any])?.count, 1)
        XCTAssertFalse(String(decoding: try XCTUnwrap(probe.snapshot.requests.last?.httpBody), as: UTF8.self).contains("discard"))
    }

    func testHTTP429BackoffKeepsBodyAndDoesNotDuplicateTurn() async throws {
        let probe = TPMProbe()
        let client = makeClient(probe) { index in
            index == 1 ? TPMProbe.response("quota", status: 429, retryAfter: 2) : TPMProbe.success(index)
        }
        await client.setEventHandler { probe.observe($0) }
        try await client.sendUserText("one", attachedJPEG: Data([1]))
        let window = await client.conversationSnapshot()
        XCTAssertEqual(window.items.count, 2)
        XCTAssertEqual(window.retainedScreenshotCount, 1)
        let delay = try XCTUnwrap(probe.snapshot.delays.first)
        XCTAssertTrue((2...3).contains(delay))
        XCTAssertTrue(probe.snapshot.errors.isEmpty)
        XCTAssertEqual(probe.snapshot.deltas, ["stop\n"])
        XCTAssertEqual(probe.snapshot.requests.count, 2)
        XCTAssertEqual(probe.snapshot.requests.first?.httpBody, probe.snapshot.requests.last?.httpBody)
    }

    func testLongRetryAfterDefersInsteadOfSleepingAndRestoresPrunedPrefix() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate(clock: { probe.snapshot.clock })
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(fileURLWithPath: "/"), statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": "37", "retry-after-ms": "42000"]
        ))
        let retryAfter = ResponsesRateLimitGate.retryAfter(response)
        XCTAssertEqual(retryAfter, 42)
        let client = makeClient(probe, gate: gate, watermark: 2) { index in
            index == 2 ? TPMProbe.response("quota", status: 429, retryAfter: retryAfter) : TPMProbe.success(index)
        }
        try await client.sendUserText("first", attachedJPEG: Data([1]))
        let baseline = await client.conversationSnapshot()
        do {
            try await client.sendUserText("prunes", attachedJPEG: Data([2]))
            XCTFail("Expected HTTP failure")
        } catch ResponsesError.httpError(let status, _) {
            XCTAssertEqual(status, 429)
        }
        let after = await client.conversationSnapshot()
        let rid = await client.currentServerResponseID()
        XCTAssertEqual(after, baseline)
        XCTAssertEqual(rid, "resp_1")
        XCTAssertTrue(probe.snapshot.delays.isEmpty)
        XCTAssertEqual(gate.remaining, 42)
        probe.history.withLock { $0.clock += 42 }
        XCTAssertFalse(gate.isCoolingDown)
    }

    func testDeltaBeforeThrottleNeverReplaysSideEffects() async throws {
        let probe = TPMProbe()
        let client = makeClient(probe) { _ in
            TPMProbe.response(TPMProbe.chunk("click\n") + TPMProbe.limited)
        }
        await client.setEventHandler { probe.observe($0) }
        try await client.sendUserText("click once")
        XCTAssertEqual(probe.snapshot.requests.count, 1)
        XCTAssertEqual(probe.snapshot.deltas, ["click\n"])
        XCTAssertTrue(probe.snapshot.delays.isEmpty)
        XCTAssertEqual(probe.snapshot.errors.count, 1)
        let window = await client.conversationSnapshot()
        XCTAssertTrue(window.items.isEmpty)
    }

    func testSupersedingTurnCancelsBackoffAndPreservesNextRequest() async throws {
        let probe = TPMProbe()
        let client = makeClient(probe, sleep: { _ in try await Task.sleep(for: .seconds(10)) }) { index in
            index == 2 ? TPMProbe.response(TPMProbe.limited) : TPMProbe.success(index)
        }
        try await client.sendUserText("first")
        let pending = Task { try await client.sendUserText("interrupted", attachedJPEG: Data([4])) }
        try await waitFor { !probe.snapshot.delays.isEmpty }
        try await client.sendUserText("second")
        try await pending.value
        XCTAssertEqual(probe.snapshot.requests.count, 3)
        XCTAssertEqual(try probe.payload(2)["previous_response_id"] as? String, "resp_1")
        let window = await client.conversationSnapshot()
        XCTAssertEqual(window.items.count, 4)
        XCTAssertEqual(window.retainedScreenshotCount, 0)
    }

    func testBackgroundThrottleIsSharedWithKVSpeculationAndMemoryThenExpires() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate(clock: { probe.snapshot.clock })
        let client = makeClient(probe, gate: gate) { _ in TPMProbe.response("", status: 429) }
        let initial = await client.startSpeculativeResponse("early", attachedJPEG: nil)
        XCTAssertNotNil(initial)
        try await waitFor { gate.isCoolingDown }
        XCTAssertEqual(gate.remaining, 35)
        let isolated = await client.conversationSnapshot()
        XCTAssertTrue(isolated.items.isEmpty)
        XCTAssertEqual(client.speculativeSkipReason, "rate_limit_cooldown")
        let skipped = await client.startSpeculativeResponse("late", attachedJPEG: nil)
        XCTAssertNil(skipped)
        let warmResult = await client.prewarmKVCache()
        XCTAssertEqual(warmResult, .rateLimited)
        XCTAssertFalse(warmResult.shouldAllowConnectionPrewarmFallback)
        XCTAssertEqual(probe.snapshot.requests.count, 1)
        XCTAssertTrue(probe.snapshot.delays.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let memory = MemoryConsolidator(
            store: VFSMemoryStore(rootDirectory: root),
            config: config, telemetry: TelemetryLogger(enabledOverride: false),
            httpExecutor: { _ in
                probe.history.withLock { $0.backgroundCalls += 1 }
                return (Data(), 429)
            },
            rateLimitGate: gate
        )
        let records = [MemoryTrajectoryRecord(userPrompt: "remember this")]
        let blocked = await memory.consolidate(records: records, reason: .explicitUserCue)
        XCTAssertEqual(blocked.skipReason, "rate_limit_cooldown")
        XCTAssertEqual(probe.snapshot.backgroundCalls, 0)
        probe.history.withLock { $0.clock += 36 }
        XCTAssertNil(client.speculativeSkipReason)
        let result = await memory.consolidate(records: records, reason: .explicitUserCue)
        XCTAssertEqual(result.skipReason, "http_429")
        XCTAssertEqual(probe.snapshot.backgroundCalls, 1)
        XCTAssertTrue(gate.isCoolingDown)
        XCTAssertEqual(client.speculativeSkipReason, "rate_limit_cooldown")
    }

    func testPromotedStreamRateLimitRetriesOnceOnTheSameGeneration() async throws {
        let probe = TPMProbe()
        let pair = AsyncThrowingStream<Data, Error>.makeStream()
        let client = makeClient(probe) { index in
            index == 2 ? ResponsesHTTPStreamResponse(statusCode: 200, chunks: pair.stream) : TPMProbe.success(index)
        }
        try await client.sendUserText("prior")
        let generations = OSAllocatedUnfairLock(initialState: [UInt64]())
        await client.setVersionedEventHandler { event, generation in
            probe.observe(event)
            if let generation { generations.withLock { $0.append(generation) } }
        }
        let speculative = await client.startSpeculativeResponse("next", attachedJPEG: Data([1]))
        let handle = try XCTUnwrap(speculative)
        try await waitFor { probe.snapshot.requests.count == 2 }
        guard case .promoted(let snapshot) = await client.promoteSpeculativeResponse(id: handle) else {
            return XCTFail("Pending speculation should promote")
        }
        pair.continuation.yield(Data(TPMProbe.limited.utf8))
        pair.continuation.finish()
        try await waitFor { await client.currentServerResponseID() == "resp_3" }
        let window = await client.conversationSnapshot()
        XCTAssertEqual(window.items.count, 4)
        XCTAssertEqual(window.retainedScreenshotCount, 1)
        XCTAssertEqual(probe.snapshot.delays.count, 1)
        XCTAssertTrue(probe.snapshot.errors.isEmpty)
        XCTAssertEqual(probe.snapshot.deltas, ["stop\n"])
        XCTAssertEqual(probe.snapshot.requests[1].httpBody, probe.snapshot.requests[2].httpBody)
        XCTAssertEqual(generations.withLock { Set($0) }, [try XCTUnwrap(snapshot.responseGeneration)])
    }

    func testKVThrottleBlocksOtherClientsButForegroundCanStillComplete() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate()
        let warmer = ResponsesClient(
            config: config, telemetry: TelemetryLogger(enabledOverride: false),
            kvWarmupExecutorOverride: { _ in (Data(), 429) },
            rateLimitGate: gate
        )
        let other = makeClient(probe, gate: gate) { index in TPMProbe.success(index) }
        let outcome = await warmer.prewarmKVCache()
        XCTAssertEqual(outcome, .failed)
        let skipped = await other.prewarmKVCache()
        XCTAssertEqual(skipped, .rateLimited)
        XCTAssertEqual(other.speculativeSkipReason, "rate_limit_cooldown")
        try await other.sendUserText("priority")
        XCTAssertEqual(probe.snapshot.requests.count, 1)
        let rid = await other.currentServerResponseID()
        XCTAssertEqual(rid, "resp_1")
    }

    @MainActor
    func testDesktopSessionOnlyCompactsAfterFinishingTheLastContinuation() async throws {
        _ = NSApplication.shared
        let probe = TPMProbe()
        let client = makeClient(probe) { index in
            TPMProbe.success(index, text: index == 6 ? "press up\n" : "stop\n")
        }
        for index in 1...5 {
            try await client.sendUserText("prior \(index)", attachedJPEG: Data([UInt8(index)]))
        }
        let state = AppState()
        let session = makeSession(client: client, frame: try frame(), state: state)
        session.submitTextPrompt("Refresh")
        try await waitFor { probe.snapshot.requests.count >= 7 && state.phase == .idle }
        XCTAssertEqual(try probe.payload(6)["previous_response_id"] as? String, "resp_6")
        let snapshot = await client.conversationSnapshot()
        XCTAssertEqual(snapshot.retainedScreenshotCount, 2)
        XCTAssertEqual(snapshot.prunedScreenshotCount, 5)
        let rid = await client.currentServerResponseID()
        XCTAssertNil(rid)
    }

    func testRegularSpeculativeAndWarmupTokenCaps() async throws {
        let probe = TPMProbe()
        let client = makeClient(probe) { index in TPMProbe.success(index) }
        let warm = await client.prewarmKVCache()
        XCTAssertEqual(warm, .warmed)
        let speculativeID = await client.startSpeculativeResponse("preview", attachedJPEG: nil)
        let handle = try XCTUnwrap(speculativeID)
        try await waitFor { probe.snapshot.requests.count == 2 }
        await client.discardSpeculativeResponse(id: handle)
        try await client.sendUserText("real")
        XCTAssertEqual(try probe.payload(0)["max_output_tokens"] as? Int, 16)
        XCTAssertEqual(try probe.payload(1)["max_output_tokens"] as? Int, 1024)
        XCTAssertEqual(try probe.payload(2)["max_output_tokens"] as? Int, 1024)

        let override = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://issue60.openai.azure.com",
            "SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS": "512"
        ])
        let other = makeClient(probe, config: override) { index in TPMProbe.success(index) }
        try await other.sendUserText("configured")
        XCTAssertEqual(try probe.payload(3)["max_output_tokens"] as? Int, 512)
    }

    func testWatermarkAndRealTurnCompactionGateSpeculationByRetainedImages() async throws {
        let probe = TPMProbe()
        let client = makeClient(probe) { index in TPMProbe.success(index) }
        let jpeg = Data([0x22])
        for index in 1...12 {
            try await client.sendUserText("step \(index)", attachedJPEG: jpeg)
            if index == 7 { XCTAssertNil(client.speculativeSkipReason) }
            if index == 8 {
                let handle = await client.startSpeculativeResponse("skip", attachedJPEG: jpeg)
                XCTAssertNil(handle)
                XCTAssertEqual(client.speculativeSkipReason, "image_budget")
            }
        }
        let pruned = await client.conversationSnapshot()
        XCTAssertEqual(pruned.retainedScreenshotCount, 4)
        XCTAssertEqual(pruned.prunedScreenshotCount, 8)
        XCTAssertNil(client.speculativeSkipReason)
        XCTAssertEqual(probe.snapshot.requests.count, 12)
        await client.compactAfterCompletedTurn()
        let retained = await client.currentServerResponseID()
        XCTAssertEqual(retained, "resp_12")
        try await client.sendUserText("step 13", attachedJPEG: Data([0x33]))
        try await client.sendUserText("step 14", attachedJPEG: Data([0x44]))
        await client.compactAfterCompletedTurn()
        let end = await client.conversationSnapshot()
        let reset = await client.currentServerResponseID()
        XCTAssertNil(reset)
        XCTAssertEqual(end.retainedScreenshotCount, 2)
        XCTAssertEqual(end.promptCacheKey, pruned.promptCacheKey)
        XCTAssertEqual(end.instructions, pruned.instructions)
        XCTAssertEqual(end.items.count, 28)
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: end.serializedInput()), as: UTF8.self)
        XCTAssertTrue(encoded.contains(Data([0x33]).base64EncodedString()))
        XCTAssertTrue(encoded.contains(Data([0x44]).base64EncodedString()))
        XCTAssertFalse(encoded.contains(jpeg.base64EncodedString()))
        try await client.sendUserText("new task")
        XCTAssertNil(try probe.payload(14)["previous_response_id"])
        try await client.sendUserText("continuation")
        XCTAssertEqual(try probe.payload(15)["previous_response_id"] as? String, "resp_15")
    }

    @MainActor
    private func frame(luma: UInt8 = 40, display: CGDirectDisplayID = 501) throws -> CapturedFrame {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 5120,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return CapturedFrame(
            cgImage: try XCTUnwrap(context.makeImage()),
            jpegData: Data([0xff, 0xd8, luma, 0xff, 0xd9]),
            geometry: DisplayGeometry(
                displayID: display, originX: 0, originY: 0,
                screenWidth: 2560, screenHeight: 1440, imageWidth: 1280, imageHeight: 720,
                backingScaleFactor: 2
            ),
            thumbnail: Array(repeating: luma, count: 640), capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    private func makeSession(
        client: ResponsesClient, frame: CapturedFrame, state: AppState
    ) -> DesktopSession {
        let session = DesktopSession(
            state: state, config: config, realtime: client, telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Fixture", bundleID: "test.app", pid: 777) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { frame.geometry.displayID }
        session.frontmostWindowIDProviderForTesting = { _ in 88 }
        return session
    }

    @MainActor
    func testSleepOnlyUnchangedContinuationIsTextOnlyAndDifferentFramesAreKept() async throws {
        _ = NSApplication.shared
        let base = try frame()
        XCTAssertTrue(DesktopSession.isScreenUnchangedAfterSleep(previous: base, current: try frame(luma: 41)))
        XCTAssertFalse(DesktopSession.isScreenUnchangedAfterSleep(previous: base, current: try frame(luma: 90)))
        XCTAssertFalse(DesktopSession.isScreenUnchangedAfterSleep(previous: base, current: try frame(display: 502)))
        XCTAssertFalse(DesktopSession.isScreenUnchangedAfterSleep(previous: nil, current: base))
        let probe = TPMProbe()
        let client = makeClient(probe) { index in
            TPMProbe.success(index, text: index == 1 ? "sleep 1000\n" : "stop\n")
        }
        let state = AppState()
        let session = makeSession(client: client, frame: base, state: state)
        session.submitTextPrompt("Wait for the view")
        try await waitFor { probe.snapshot.requests.count == 2 && state.phase == .idle }
        let payload = try probe.payload(1)
        let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        XCTAssertTrue(serialized.contains("[Screen unchanged after sleep]"))
        XCTAssertFalse(serialized.contains("input_image"))
        XCTAssertEqual(payload["previous_response_id"] as? String, "resp_1")
        let window = await client.conversationSnapshot()
        XCTAssertEqual(window.retainedScreenshotCount, 1)
        XCTAssertTrue(SkydiveSystemPrompt.buildSessionPrompt().contains("sleep 1000 hard"))
        XCTAssertFalse(SkydiveSystemPrompt.buildSessionPrompt().contains("sleep 800"))
    }

    @MainActor
    func testTwoMismatchesTripSpeculationBreakerAndRecoverAfterCooldown() async throws {
        _ = NSApplication.shared
        let probe = TPMProbe()
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-breaker-uid-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(config: config, enabledOverride: true, eventsFileURL: eventsURL)
        let client = makeClient(probe) { index in TPMProbe.success(index) }
        let state = AppState()
        let baseFrame = try frame()
        let session = DesktopSession(
            state: state, config: config, realtime: client, telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in baseFrame },
                frontmostAppProvider: { AppIdentity(name: "Fixture", bundleID: "test.app", pid: 777) },
                postActionSleep: { _ in }
            )
        )
        session.activeDisplayIDProviderForTesting = { 501 }
        session.frontmostWindowIDProviderForTesting = { _ in 88 }
        session.monotonicNowProvider = { probe.snapshot.clock }
        state.isVoiceActive = true
        state.phase = .listening
        await session.wireRealtimeEventsForTesting()
        func begin(_ partial: String, uid: String) {
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: uid)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
        }
        for turn in 1...2 {
            let uid = "u00\(turn)"
            begin("preview", uid: uid)
            try await waitFor { probe.snapshot.requests.count == turn * 2 - 1 }
            session.dispatchEventForTesting(.userTranscript("corrected", isFinal: true), telemetryUtteranceID: uid)
            try await waitFor { probe.snapshot.requests.count == turn * 2 && state.phase == .listening }
            XCTAssertEqual(session.speculativeMismatchStreak, turn)
        }
        XCTAssertNotNil(session.speculativeMismatchCooldownUntil)
        begin("third", uid: "u003")
        XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting)
        XCTAssertEqual(probe.snapshot.requests.count, 4)
        probe.history.withLock { $0.clock += 36 }
        begin("resumed", uid: "u004")
        try await waitFor { probe.snapshot.requests.count == 5 }
        session.dispatchEventForTesting(.userTranscript("resumed", isFinal: true), telemetryUtteranceID: "u004")
        try await waitFor {
            let rid = await client.currentServerResponseID()
            return rid == "resp_5" && state.phase == .listening && !session.hasPendingSpeculativeTurnForTesting
        }
        XCTAssertEqual(session.speculativeMismatchStreak, 0)
        XCTAssertNil(session.speculativeMismatchCooldownUntil)
        XCTAssertEqual(probe.snapshot.requests.count, 5)

        telemetry.flush()
        let records = try String(contentsOf: eventsURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let skipped = try XCTUnwrap(records.first {
            ($0["name"] as? String) == "speculative.skipped" && ($0["reason"] as? String) == "text_mismatch_cooldown"
        })
        XCTAssertEqual(skipped["utterance_id"] as? String, "u003")
        XCTAssertEqual(skipped["trigger_source"] as? String, "speech_stopped")
        XCTAssertEqual(skipped["request_dispatched"] as? Bool, false)

        let outcomes = records.filter { ($0["name"] as? String) == "speculative.outcome" }
        XCTAssertEqual(outcomes.count, 3)
        XCTAssertEqual(outcomes.compactMap { $0["utterance_id"] as? String }, ["u001", "u002", "u004"])
        XCTAssertTrue(outcomes.allSatisfy { ($0["trigger_source"] as? String) == "speech_stopped" })
        XCTAssertTrue(outcomes.allSatisfy { ($0["request_dispatched"] as? Bool) == true })
    }

    @MainActor
    func testRateLimitGateCapsAt120sParsesMSHeaderTextHintsRejectsBare429AndIsolatesXCTestDefaults() throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate(clock: { probe.snapshot.clock })
        gate.arm(retryAfter: 900)
        XCTAssertEqual(gate.remaining, 120)

        let msResponse = try XCTUnwrap(HTTPURLResponse(
            url: URL(fileURLWithPath: "/"), statusCode: 429, httpVersion: nil,
            headerFields: ["x-ms-retry-after-ms": "2750"]
        ))
        XCTAssertEqual(ResponsesRateLimitGate.retryAfter(msResponse), 2.75)
        XCTAssertEqual(ResponsesRateLimitGate.retryAfter(nil, message: "Please retry after 12 seconds."), 12)
        XCTAssertEqual(ResponsesRateLimitGate.retryAfter(nil, message: "Busy, retry in 4.5 s"), 4.5)

        XCTAssertTrue(ResponsesRateLimitGate.isRateLimit("rate_limit_exceeded"))
        XCTAssertTrue(ResponsesRateLimitGate.isRateLimit("Too Many Requests from upstream"))
        XCTAssertTrue(ResponsesRateLimitGate.isRateLimit("Requests have exceeded token rate limit of your tier"))
        XCTAssertFalse(ResponsesRateLimitGate.isRateLimit("Unexpected error on line 429"))
        XCTAssertFalse(ResponsesRateLimitGate.isRateLimit("Payload size 4290 bytes invalid"))

        // Default clients under XCTest do not share ResponsesRateLimitGate.shared, while DesktopSession shares transport gate with default MemoryConsolidator.
        let defaultClient = ResponsesClient(config: config, telemetry: TelemetryLogger(enabledOverride: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaultMemory = MemoryConsolidator(store: VFSMemoryStore(rootDirectory: root), config: config, telemetry: TelemetryLogger(enabledOverride: false))
        XCTAssertFalse(defaultClient.rateLimitGate === ResponsesRateLimitGate.shared)
        XCTAssertFalse(defaultMemory.rateLimitGate === ResponsesRateLimitGate.shared)
        XCTAssertFalse(defaultClient.rateLimitGate === defaultMemory.rateLimitGate)

        _ = NSApplication.shared
        let sharedSession = DesktopSession(
            state: AppState(), config: config, realtime: defaultClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: VFSMemoryStore(rootDirectory: root)
        )
        XCTAssertTrue(sharedSession.memoryConsolidator.rateLimitGate === defaultClient.rateLimitGate)
    }

    @MainActor
    func testEnvMaxOutputTokensClampsTo16Through16384AndMultiSleepBatchDedupesUnchangedFrame() async throws {
        let key = "SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS"
        XCTAssertEqual(EnvConfig(values: [:]).responsesMaxOutputTokens, 1024)
        XCTAssertEqual(EnvConfig(values: [key: "4"]).responsesMaxOutputTokens, 16)
        XCTAssertEqual(EnvConfig(values: [key: "16"]).responsesMaxOutputTokens, 16)
        XCTAssertEqual(EnvConfig(values: [key: "2048"]).responsesMaxOutputTokens, 2048)
        XCTAssertEqual(EnvConfig(values: [key: "16384"]).responsesMaxOutputTokens, 16_384)
        XCTAssertEqual(EnvConfig(values: [key: "50000"]).responsesMaxOutputTokens, 16_384)

        _ = NSApplication.shared
        let probe = TPMProbe()
        let client = makeClient(probe) { index in
            TPMProbe.success(index, text: index == 1 ? "sleep 500\nsleep 500\n" : "stop\n")
        }
        let state = AppState()
        let session = makeSession(client: client, frame: try frame(), state: state)
        session.submitTextPrompt("Wait twice")
        try await waitFor { probe.snapshot.requests.count == 2 && state.phase == .idle }
        let payload = try probe.payload(1)
        let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        XCTAssertTrue(serialized.contains("[Screen unchanged after sleep]"))
        XCTAssertFalse(serialized.contains("input_image"))
        XCTAssertEqual(payload["previous_response_id"] as? String, "resp_1")
        let window = await client.conversationSnapshot()
        XCTAssertEqual(window.retainedScreenshotCount, 1)
    }

    func testCancelDuring429BackoffAfter12thImagePruneRestoresPrePrunePrefixAndRID() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate(clock: { probe.snapshot.clock })
        let client = makeClient(probe, gate: gate, watermark: 12, sleep: { _ in
            try await Task.sleep(for: .seconds(10))
        }) { index in
            index == 12 ? TPMProbe.response("quota", status: 429, retryAfter: 2) : TPMProbe.success(index)
        }
        for index in 1...11 {
            try await client.sendUserText("step \(index)", attachedJPEG: Data([UInt8(index)]))
        }
        let baseline = await client.conversationSnapshot()
        XCTAssertEqual(baseline.retainedScreenshotCount, 11)
        let ridBefore = await client.currentServerResponseID()
        XCTAssertEqual(ridBefore, "resp_11")

        let doomed = Task { try await client.sendUserText("prunes 12th", attachedJPEG: Data([12])) }
        try await waitFor { !probe.snapshot.delays.isEmpty }
        await client.cancelResponse()
        _ = try? await doomed.value

        let restored = await client.conversationSnapshot()
        let restoredRID = await client.currentServerResponseID()
        XCTAssertEqual(restored, baseline, "Cancelling during 429 backoff must restore full pre-prune 11-image window")
        XCTAssertEqual(restoredRID, "resp_11", "Cancelling during 429 backoff must preserve healthy previous_response_id")
        XCTAssertTrue(gate.isCoolingDown)

        try await client.sendUserText("after cancel")
        XCTAssertEqual(try probe.payload(12)["previous_response_id"] as? String, "resp_11")
    }

    @MainActor
    func testHTTP429ArmsCooldownBeforeErrorBodyExtendsFromResetTokensAndLogsSleepDedupMAD() async throws {
        let probe = TPMProbe()
        let gate = ResponsesRateLimitGate(clock: { probe.snapshot.clock })

        // Verify x-ratelimit-reset-tokens duration parsing & 120s cap.
        let resetResp = try XCTUnwrap(HTTPURLResponse(
            url: URL(fileURLWithPath: "/"), statusCode: 429, httpVersion: nil,
            headerFields: ["x-ratelimit-reset-tokens": "1m20s"]
        ))
        XCTAssertEqual(ResponsesRateLimitGate.retryAfter(resetResp), 80)
        let msResetResp = try XCTUnwrap(HTTPURLResponse(
            url: URL(fileURLWithPath: "/"), statusCode: 429, httpVersion: nil,
            headerFields: ["x-ratelimit-reset-tokens": "500ms"]
        ))
        XCTAssertEqual(ResponsesRateLimitGate.retryAfter(msResetResp), 0.5)

        // 1) HTTP 429 arms cooldown immediately upon receiving headers, even if cancelled before error body arrives.
        let stalledBody = AsyncThrowingStream<Data, Error>.makeStream()
        let client = makeClient(probe, gate: gate) { index in
            index == 1
                ? ResponsesHTTPStreamResponse(statusCode: 429, chunks: stalledBody.stream, retryAfter: 5)
                : TPMProbe.response(#"{"error":{"message":"Please retry after 65 seconds"}}"#, status: 429, retryAfter: 5)
        }
        let pending = Task { try await client.sendUserText("early cancel") }
        try await waitFor { gate.isCoolingDown }
        XCTAssertEqual(gate.remaining, 35)
        await client.cancelResponse()
        stalledBody.continuation.finish()
        _ = try? await pending.value
        XCTAssertTrue(gate.isCoolingDown)

        // 2) Body hint longer than header extends cooldown monotonically (still capped at 120s).
        do {
            try await client.sendUserText("body extends")
            XCTFail("Expected HTTP 429")
        } catch ResponsesError.httpError(let status, _) {
            XCTAssertEqual(status, 429)
        }
        XCTAssertEqual(gate.remaining, 65)

        // 3) Sleep dedup logs max_block_mad in telemetry.
        _ = NSApplication.shared
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-sleep-mad-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(config: config, enabledOverride: true, eventsFileURL: eventsURL)
        let sleepProbe = TPMProbe()
        let sleepClient = ResponsesClient(
            config: config, instructions: "Stable", telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in
                let idx = sleepProbe.record(req)
                return TPMProbe.success(idx, text: idx == 1 ? "sleep 600\n" : "stop\n")
            }
        )
        let state = AppState()
        let f = try frame(luma: 40)
        let session = DesktopSession(
            state: state, config: config, realtime: sleepClient, telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in f },
                frontmostAppProvider: { AppIdentity(name: "Fixture", bundleID: "test.app", pid: 777) },
                postActionSleep: { _ in }
            )
        )
        session.submitTextPrompt("Wait")
        try await waitFor { sleepProbe.snapshot.requests.count == 2 && state.phase == .idle }
        telemetry.flush()
        let lines = try String(contentsOf: eventsURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let dedupEvent = try XCTUnwrap(lines.first { ($0["name"] as? String) == "continuation.sleep_screenshot_deduped" })
        XCTAssertEqual(dedupEvent["sleep_commands"] as? Int, 1)
        XCTAssertEqual(dedupEvent["max_block_mad"] as? Double, 0.0)
    }
}
