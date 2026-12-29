import AppKit
import CoreGraphics
import Foundation
import os
import XCTest
@testable import CopilotSkydive

private struct FakeLocalDecision: LocalDecisionPredicting {
    var prewarm: @Sendable () -> Void = {}
    let predict: @Sendable (CloudDecisionSnapshot) async -> LocalDecision
    var verify: (@Sendable (String, String) async -> LocalHandoffVerdict)? = nil

    func warmUp() async { prewarm() }
    func classify(_ snapshot: CloudDecisionSnapshot) async -> LocalDecision { await predict(snapshot) }
    func verifyEarlyHandoffCompatibility(
        dispatchedPartial: String,
        finalTranscript: String
    ) async -> LocalHandoffVerdict {
        if let verify {
            return await verify(dispatchedPartial, finalTranscript)
        }
        return .abstain("unimplemented")
    }
}

// MARK: - Deterministic Mock HTTP URLProtocol for Microsoft-Decision-1.1

private final class MockDecisionHTTPProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let bodyData: Data
        let timeoutInterval: TimeInterval
    }

    enum MockBehavior: Sendable {
        case json(statusCode: Int, body: String, delayMs: UInt64 = 0)
        case redirect(location: String, statusCode: Int = 302)
        case unreachable
    }

    private static let lock = NSLock()
    private static var handler: (@Sendable (RecordedRequest) -> MockBehavior)?
    private static var recorded: [RecordedRequest] = []
    private static var inFlightCount: Int = 0
    private static var peakInFlightCount: Int = 0
    private static var completedCount: Int = 0
    private static var cancelledCount: Int = 0

    static func reset(handler: (@Sendable (RecordedRequest) -> MockBehavior)? = nil) {
        lock.withLock {
            self.handler = handler
            self.recorded.removeAll()
            self.inFlightCount = 0
            self.peakInFlightCount = 0
            self.completedCount = 0
            self.cancelledCount = 0
        }
    }

    static var requests: [RecordedRequest] { lock.withLock { recorded } }
    static var requestCount: Int { lock.withLock { recorded.count } }
    static var postRequests: [RecordedRequest] { lock.withLock { recorded.filter { $0.method == "POST" } } }
    static var getRequests: [RecordedRequest] { lock.withLock { recorded.filter { $0.method == "GET" } } }
    static var peakConcurrency: Int { lock.withLock { peakInFlightCount } }
    static var completedResponses: Int { lock.withLock { completedCount } }
    static var cancelledTasks: Int { lock.withLock { cancelledCount } }

    private let stopLock = NSLock()
    private var isStopped = false
    private var isFinished = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bodyData: Data = {
            if let direct = request.httpBody { return direct }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n > 0 { out.append(buf, count: n) } else { break }
            }
            return out
        }()
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url ?? URL(string: "https://invalid.local/")!,
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: bodyData,
            timeoutInterval: request.timeoutInterval
        )
        let currentHandler: (@Sendable (RecordedRequest) -> MockBehavior)? = Self.lock.withLock {
            Self.recorded.append(rec)
            Self.inFlightCount += 1
            if Self.inFlightCount > Self.peakInFlightCount {
                Self.peakInFlightCount = Self.inFlightCount
            }
            return Self.handler
        }

        let behavior = currentHandler?(rec) ?? .json(statusCode: 200, body: "{}", delayMs: 0)

        let finish: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let shouldDeliver = self.stopLock.withLock { () -> Bool in
                if self.isStopped || self.isFinished { return false }
                self.isFinished = true
                return true
            }
            guard shouldDeliver else { return }
            Self.lock.withLock {
                Self.inFlightCount = max(0, Self.inFlightCount - 1)
                Self.completedCount += 1
            }
            switch behavior {
            case .unreachable:
                self.client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            case .json(let statusCode, let body, _):
                let resp = HTTPURLResponse(
                    url: rec.url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/2.0",
                    headerFields: ["Content-Type": "application/json"]
                )!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(body.utf8))
                self.client?.urlProtocolDidFinishLoading(self)
            case .redirect(let location, let statusCode):
                let resp = HTTPURLResponse(
                    url: rec.url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/2.0",
                    headerFields: ["Location": location]
                )!
                let targetURL = URL(string: location) ?? rec.url
                var nextReq = self.request
                nextReq.url = targetURL
                self.client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: resp)
                // If the session delegate declines the redirect (`completionHandler(nil)`), deliver the 3xx response.
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        switch behavior {
        case .json(_, _, let delayMs) where delayMs > 0:
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .milliseconds(Int(delayMs)),
                execute: finish
            )
        default:
            DispatchQueue.global(qos: .userInitiated).async(execute: finish)
        }
    }

    override func stopLoading() {
        let shouldCountCancel = stopLock.withLock { () -> Bool in
            if isStopped || isFinished { return false }
            isStopped = true
            return true
        }
        if shouldCountCancel {
            Self.lock.withLock {
                Self.inFlightCount = max(0, Self.inFlightCount - 1)
                Self.cancelledCount += 1
            }
        }
    }
}

// MARK: - Deterministic Helpers

private final class DecisionFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 500.0) { self.current = start }
    var now: TimeInterval { lock.withLock { current } }
    func advance(ms: Double) { lock.withLock { current += ms / 1000.0 } }
}

private actor DecisionControlledSSEHandle {
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var terminated = false

    func attach(_ cont: AsyncThrowingStream<Data, Error>.Continuation) { continuation = cont }
    func yieldSSE(_ payload: String) { continuation?.yield(Data(payload.utf8)) }
    func finish() {
        continuation?.finish()
        continuation = nil
    }
    func markTerminated() { terminated = true }
    var isTerminated: Bool { terminated }
}

private actor DecisionResponsesRecorder {
    struct Entry {
        let bodyData: Data
        let handle: DecisionControlledSSEHandle
    }

    private var entries: [Entry] = []

    func record(request: URLRequest, handle: DecisionControlledSSEHandle) {
        entries.append(Entry(bodyData: request.httpBody ?? Data(), handle: handle))
    }

    func requestCount() -> Int { entries.count }
    func handle(at idx: Int) -> DecisionControlledSSEHandle? {
        guard idx >= 0 && idx < entries.count else { return nil }
        return entries[idx].handle
    }
    func decodedBody(at idx: Int) throws -> [String: Any] {
        guard idx >= 0 && idx < entries.count else { return [:] }
        return (try JSONSerialization.jsonObject(with: entries[idx].bodyData) as? [String: Any]) ?? [:]
    }
    func userMessageText(at idx: Int) throws -> String {
        let obj = try decodedBody(at: idx)
        guard let input = obj["input"] as? [[String: Any]] else { return "" }
        var texts: [String] = []
        for item in input {
            if let content = item["content"] as? [[String: Any]] {
                for part in content {
                    if let t = part["text"] as? String { texts.append(t) }
                }
            }
        }
        return texts.joined(separator: "\n")
    }
    func rawBodyText(at idx: Int) -> String {
        guard idx >= 0 && idx < entries.count else { return "" }
        return String(decoding: entries[idx].bodyData, as: UTF8.self)
    }
}

// MARK: - CloudDecisionSidecarTests

final class CloudDecisionSidecarTests: XCTestCase {

    override func tearDown() {
        MockDecisionHTTPProtocol.reset()
        super.tearDown()
    }

    private static let verifiedCanStartResponseJSON = """
    {"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.9965},"is_cancel_or_correction":{"type":"noul","noul":0.0002}},"usage":{"input_tokens":265,"output_tokens":2}}
    """

    private static let holdResponseJSON = """
    {"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.42},"is_cancel_or_correction":{"type":"noul","noul":0.01}},"usage":{"input_tokens":250,"output_tokens":2}}
    """

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.decision.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSolidFrame(displayID: CGDirectDisplayID = 801) throws -> CapturedFrame {
        let width = 1280
        let height = 720
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 32, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeTelemetryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-decision-telemetry-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(at url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return content.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    private func sseCompletedPayload(responseID: String, deltas: [String]) -> String {
        var out = "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}\n\n"
        for d in deltas {
            let escaped = d
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            out += "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(escaped)\"}\n\n"
        }
        out += "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":120,\"output_tokens\":18}}}\n\n"
        return out
    }

    @MainActor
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

    @MainActor
    private func makeSessionFixture(
        envExtra: [String: String] = [:],
        localModel: (any LocalDecisionPredicting)? = nil,
        handoffTimeoutSeconds: TimeInterval = CloudDecisionSidecarClient.handoffRequestTimeoutSeconds,
        clock: DecisionFakeClock,
        telemetryURL: URL? = nil,
        responsesRecorder: DecisionResponsesRecorder
    ) throws -> (session: DesktopSession, state: AppState, cleanup: () -> Void) {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        var values: [String: String] = [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.openai.azure.com/",
            "AZURE_OPENAI_API_KEY": "test-responses-key",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_TELEMETRY": telemetryURL == nil ? "0" : "1",
            "SKYDIVE_TELEMETRY_SCREENSHOTS": "0",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_DECISION_API_KEY": "test-decision-key",
        ]
        for (k, v) in envExtra { values[k] = v }
        let cfg = EnvConfig(values: values)
        let telemetry: TelemetryLogger
        if let telemetryURL {
            telemetry = TelemetryLogger(
                config: cfg,
                enabledOverride: true,
                keepTextOverride: true,
                eventsFileURL: telemetryURL
            )
        } else {
            telemetry = TelemetryLogger(enabledOverride: false)
        }
        let frame = try makeSolidFrame()
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "decision-test-\(UUID().uuidString)",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-responses-key"] },
            streamExecutorOverride: { req in
                let handle = DecisionControlledSSEHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await responsesRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let sidecar = CloudDecisionSidecarClient(
            config: cfg,
            localModel: localModel,
            handoffTimeoutSeconds: handoffTimeoutSeconds,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 801) },
                postActionSleep: { _ in }
            ),
            cloudDecisionSidecar: sidecar
        )
        session.monotonicNowProvider = { clock.now }
        session.nowProvider = { clock.now }
        return (session, state, cleanup)
    }

    private func partial(_ text: String, chain: String = "local") -> CloudDecisionSnapshot {
        .init(speechChainID: chain, combinedText: text, chainStartedAtMonotonic: 0,
              timestampMonotonic: 1.3, frontmostApp: "Finder")
    }

    private static func gemmaReply(
        _ request: MockDecisionHTTPProtocol.RecordedRequest,
        start: Double = 0.9999, cancel: Double = 1e-8, delay: UInt64 = 0
    ) -> MockDecisionHTTPProtocol.MockBehavior {
        let body = (try? JSONSerialization.jsonObject(with: request.bodyData)) as? [String: Any]
        switch request.url.path {
        case "/health": return .json(statusCode: 200, body: #"{"status":"ok"}"#)
        case "/tokenize":
            let id = body?["content"] as? String == "true" ? 3397 : 4530
            return .json(statusCode: 200, body: "{\"tokens\":[\(id)]}")
        case "/apply-template":
            let messages = body?["messages"] as? [[String: String]]
            let prefix = messages?.first?["content"]?.contains("can_start_now") == true ? "start" : "cancel"
            return .json(statusCode: 200, body: "{\"prompt\":\"\(prefix)$STATE$end\"}")
        case "/completion":
            let p = body?["id_slot"] as? Int == 0 ? start : cancel
            return .json(statusCode: 200, body: """
                {"tokens_predicted":1,"completion_probabilities":[{"top_probs":[
                    {"id":4530,"prob":\(1 - p)},{"id":3397,"prob":\(p)}]}]}
                """, delayMs: delay)
        default:
            XCTFail("Unexpected Decision route")
            return .json(statusCode: 404, body: "{}")
        }
    }

    private func gemmaClient(_ extra: [String: String] = [:]) -> CloudDecisionSidecarClient {
        let values = ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_CLOUD_DECISION_MODE": "active"]
            .merging(extra) { _, new in new }
        return CloudDecisionSidecarClient(
            config: EnvConfig(values: values), protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
    }

    func testLocalGemmaActiveSlotsCalibrationAndTemplateReuse() async throws {
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_DECISION_BACKEND": "local"]).cloudDecisionMode, .active)
        MockDecisionHTTPProtocol.reset { request in
            let text = String(decoding: request.bodyData, as: UTF8.self)
            return Self.gemmaReply(request, start: text.contains("unclear") ? 0.9 : 0.9999,
                                   cancel: text.contains("stop") ? 1e-7 : 1e-8, delay: 30)
        }
        let off = gemmaClient(["SKYDIVE_CLOUD_DECISION_MODE": "off"])
        await off.warmUp()
        let disabled = await off.evaluate(snapshot: partial("disabled"))
        XCTAssertNil(disabled)
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 0)
        let client = gemmaClient()
        await client.warmUp()
        let prediction = await client.evaluate(snapshot: partial("private phrase"))
        let result = try XCTUnwrap(prediction)
        XCTAssertEqual(result.mode, .active)
        XCTAssertEqual(result.outcome, .dispatchEarly)
        XCTAssertEqual(try XCTUnwrap(result.canStartNow), 0.9093383831396887, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(result.isCancelOrCorrection), 0.02084936377056318, accuracy: 1e-12)
        XCTAssertEqual(result.telemetryFields["backend"] as? String, "local")
        XCTAssertEqual(result.telemetryFields["can_start_now"] as? Double, result.canStartNow)
        XCTAssertEqual(result.telemetryFields["is_cancel_or_correction"] as? Double, result.isCancelOrCorrection)
        XCTAssertFalse(String(describing: result.telemetryFields).contains("private phrase"))
        let hold = await client.evaluate(snapshot: partial("unclear", chain: "second"))
        let correction = await client.evaluate(snapshot: partial("stop", chain: "third"))
        XCTAssertEqual(hold?.outcome, .hold)
        XCTAssertEqual(correction?.outcome, .cancelOrCorrection)
        XCTAssertEqual(correction?.wouldDispatch, false)
        let requests = MockDecisionHTTPProtocol.requests
        XCTAssertTrue(requests.allSatisfy { $0.url.host == "127.0.0.1" && $0.url.port == 8088 })
        XCTAssertEqual(requests.map(\.url.path).prefix(5), ["/health", "/tokenize", "/tokenize", "/apply-template", "/apply-template"])
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 1)
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 2)
        let templates = try requests.filter { $0.url.path == "/apply-template" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0.bodyData) as? [String: Any])
        }
        for template in templates {
            XCTAssertEqual(template["add_generation_prompt"] as? Bool, true)
            XCTAssertEqual(template["chat_template_kwargs"] as? [String: Bool], ["enable_thinking": false])
        }
        let messages = try XCTUnwrap(templates.first?["messages"] as? [[String: String]])
        XCTAssertTrue(messages.first?["content"]?.contains("首步明确即可") == true)
        XCTAssertEqual(messages.last?["content"], "$STATE$")
        let completions = try requests.filter { $0.url.path == "/completion" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0.bodyData) as? [String: Any])
        }
        XCTAssertEqual(completions.count, 8)
        XCTAssertEqual(completions.prefix(2).compactMap { $0["id_slot"] as? Int }.sorted(), [0, 1])
        for request in completions.prefix(2) {
            let axis = request["id_slot"] as? Int == 0 ? "start" : "cancel"
            XCTAssertEqual(
                request["prompt"] as? String,
                axis + #"{"active_turn_status":"idle","frontmost_app":"","user_partial_transcript":""}end"#
            )
        }
        let firstLiveCompletions = Array(completions.dropFirst(2).prefix(2))
        XCTAssertEqual(firstLiveCompletions.compactMap { $0["id_slot"] as? Int }.sorted(), [0, 1])
        for request in firstLiveCompletions {
            let axis = request["id_slot"] as? Int == 0 ? "start" : "cancel"
            XCTAssertEqual(request["prompt"] as? String, axis + #"{"active_turn_status":"idle","frontmost_app":"Finder","user_partial_transcript":"private phrase"}end"#)
            XCTAssertEqual(request["logit_bias"] as? [[Double]], [[3397, 75], [4530, 75]])
            XCTAssertEqual(request["cache_prompt"] as? Bool, true)
            XCTAssertEqual(request["post_sampling_probs"] as? Bool, true)
            XCTAssertEqual(request["n_predict"] as? Int, 1)
            XCTAssertEqual(request["n_probs"] as? Int, 2)
        }
    }

    func testGemmaRejectsNonLoopbackRedirectsAndMalformedResponses() async {
        let ipv6 = EnvConfig(values: ["SKYDIVE_DECISION_LOCAL_URL": "http://[::1]:8088"])
        XCTAssertEqual(ipv6.decisionLocalURL?.absoluteString, "http://[::1]:8088")
        for blank in ["", "   "] {
            let blankURL = EnvConfig(values: ["SKYDIVE_DECISION_LOCAL_URL": blank])
            XCTAssertEqual(blankURL.decisionLocalURL?.absoluteString, "http://127.0.0.1:8088")
        }
        MockDecisionHTTPProtocol.reset()
        for url in ["https://example.com", "http://10.0.0.1:8088", "https://localhost",
                    "http://127.0.0.1@example.com", "http://localhost.evil.example", "http://localhost/path"] {
            let client = gemmaClient(["SKYDIVE_DECISION_LOCAL_URL": url])
            await client.warmUp()
            let result = await client.evaluate(snapshot: partial("private"))
            XCTAssertEqual(result?.abstainReason, "non_loopback_local_url")
        }
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 0)
        for host in ["localhost", "[::1]"] {
            MockDecisionHTTPProtocol.reset { _ in .redirect(location: "https://example.com") }
            let client = gemmaClient(["SKYDIVE_DECISION_LOCAL_URL": "http://\(host):8088"])
            let result = await client.evaluate(snapshot: partial("private"))
            XCTAssertEqual(result?.abstainReason, "non_loopback_local_url")
            XCTAssertEqual(MockDecisionHTTPProtocol.requests.map(\.url.path), ["/health"])
        }
        for (path, body, reason) in [
            ("/tokenize", #"{"tokens":[1,2]}"#, "invalid_label_tokens"),
            ("/apply-template", #"{"prompt":"missing"}"#, "invalid_local_template"),
            ("/completion", #"{"tokens_predicted":1,"completion_probabilities":[{"top_probs":[{"id":3397,"prob":1},{"id":7,"prob":0}]}]}"#, "invalid_local_completion"),
            ("/completion", #"{"tokens_predicted":1,"completion_probabilities":[{"top_probs":[{"id":3397,"prob":0.1},{"id":4530,"prob":0.2}]}]}"#, "invalid_local_completion"),
        ] {
            MockDecisionHTTPProtocol.reset { $0.url.path == path ? .json(statusCode: 200, body: body) : Self.gemmaReply($0) }
            let result = await gemmaClient().evaluate(snapshot: partial("private"))
            XCTAssertEqual(result?.abstainReason, reason)
        }
    }

    @MainActor
    func testGemmaCancelledClassificationCancelsSharedWarmUpAndAllowsRetry() async {
        let firstHealth = OSAllocatedUnfairLock(initialState: true)
        MockDecisionHTTPProtocol.reset { request in
            if request.url.path == "/health", firstHealth.withLock({ first in
                defer { first = false }
                return first
            }) {
                return .json(statusCode: 200, body: #"{"status":"ok"}"#, delayMs: 350)
            }
            return Self.gemmaReply(request)
        }
        let model = LlamaGemmaDecisionSidecar(config: EnvConfig(values: [:]),
                                             protocolClasses: [MockDecisionHTTPProtocol.self])
        let warm = Task { await model.warmUp() }
        let started = await waitUntil { MockDecisionHTTPProtocol.getRequests.count == 1 }
        XCTAssertTrue(started)
        let snapshot = partial("Search Bob")
        let classification = Task { await model.classify(snapshot) }
        classification.cancel()
        let result = await classification.value
        await warm.value
        XCTAssertEqual(result, .abstain("chain_cancelled"))
        let cancelled = await waitUntil { MockDecisionHTTPProtocol.cancelledTasks == 1 }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(MockDecisionHTTPProtocol.requests.map(\.url.path), ["/health"])

        let retry = await model.classify(snapshot)
        guard case .scores = retry else { return XCTFail("Expected scores after retry; got \(retry)") }
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 2)
    }

    @MainActor
    func testGemmaTimeoutAndCancellationDrainBothSlots() async {
        for cancel in [false, true] {
            MockDecisionHTTPProtocol.reset { Self.gemmaReply($0, delay: 500) }
            let client = gemmaClient(["SKYDIVE_DECISION_TIMEOUT_MS": cancel ? "850" : "150"])
            await client.warmUp()
            let first = Task { await client.evaluate(snapshot: partial("private")) }
            let launched = await waitUntil { MockDecisionHTTPProtocol.requestCount == 9 }
            XCTAssertTrue(launched)
            let pending = await client.evaluate(snapshot: partial("queued revision"))
            XCTAssertNil(pending)
            if cancel { await client.cancelChain("local") }
            let result = await first.value
            XCTAssertEqual(result?.abstainReason, cancel ? "chain_cancelled" : "timeout")
            await client.endChain("local")
            let drained = await waitUntil { await !client.isPhysicalInFlightForTesting }
            XCTAssertTrue(drained)
            XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 9)
        }
    }

    func testGemmaWarmUpSendsCompletionsToBothSlotsWithBaselineStateAndDedicatedTimeout() async throws {
        MockDecisionHTTPProtocol.reset { Self.gemmaReply($0, delay: 20) }
        let client = gemmaClient()
        await client.warmUp()

        let warmUpRequests = MockDecisionHTTPProtocol.requests
        XCTAssertEqual(
            warmUpRequests.map(\.url.path),
            ["/health", "/tokenize", "/tokenize", "/apply-template", "/apply-template", "/completion", "/completion"]
        )
        let warmUpCompletions = warmUpRequests.filter { $0.url.path == "/completion" }
        XCTAssertEqual(warmUpCompletions.count, 2)
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 2)

        let decodedWarmUp = try warmUpCompletions.map { req -> (RecordedRequest: MockDecisionHTTPProtocol.RecordedRequest, body: [String: Any]) in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: req.bodyData) as? [String: Any])
            return (req, body)
        }
        XCTAssertEqual(decodedWarmUp.compactMap { $0.body["id_slot"] as? Int }.sorted(), [0, 1])
        for (req, body) in decodedWarmUp {
            let axis = body["id_slot"] as? Int == 0 ? "start" : "cancel"
            XCTAssertEqual(
                body["prompt"] as? String,
                axis + #"{"active_turn_status":"idle","frontmost_app":"","user_partial_transcript":""}end"#
            )
            XCTAssertEqual(body["cache_prompt"] as? Bool, true)
            XCTAssertEqual(body["n_predict"] as? Int, 1)
            XCTAssertEqual(body["n_probs"] as? Int, 2)
            XCTAssertEqual(body["post_sampling_probs"] as? Bool, true)
            XCTAssertEqual(body["logit_bias"] as? [[Double]], [[3397, 75], [4530, 75]])
            XCTAssertEqual(req.timeoutInterval, LlamaGemmaDecisionSidecar.warmUpRequestTimeoutSeconds, accuracy: 1e-9)
        }

        // Subsequent warmUp() calls after both slots succeed are idempotent (no redundant dummy completions).
        await client.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 7)

        // Live classify() still enforces the tighter hardRequestTimeoutSeconds (not loosened to warm-up timeout).
        let verdict = await client.evaluate(snapshot: partial("open Safari"))
        XCTAssertEqual(verdict?.outcome, .dispatchEarly)
        let liveCompletions = MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/completion" }.dropFirst(2)
        XCTAssertEqual(liveCompletions.count, 2)
        for req in liveCompletions {
            XCTAssertEqual(req.timeoutInterval, CloudDecisionSidecarClient.hardRequestTimeoutSeconds, accuracy: 1e-9)
        }
    }

    @MainActor
    func testGemmaWarmUpFailureDoesNotBlockLiveClassifyAndIsCancellationSafe() async throws {
        // Part A (P1): Live classify() preempts an in-flight slow warm-up /completion immediately,
        // cancelling both warm-up HTTP slot requests while keeping cached setup (/health + templates).
        let warmUpMockHits = OSAllocatedUnfairLock(initialState: 0)
        MockDecisionHTTPProtocol.reset { request in
            if request.url.path == "/completion",
               let body = (try? JSONSerialization.jsonObject(with: request.bodyData)) as? [String: Any],
               let prompt = body["prompt"] as? String,
               prompt.contains(#""user_partial_transcript":"""#) {
                warmUpMockHits.withLock { $0 += 1 }
                return .json(statusCode: 200, body: #"{"error":"slow_warmup"}"#, delayMs: 3000)
            }
            return Self.gemmaReply(request)
        }
        let model = LlamaGemmaDecisionSidecar(
            config: EnvConfig(values: [:]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        let warm = Task { await model.warmUp() }
        let warmCompletionsStarted = await waitUntil {
            warmUpMockHits.withLock { $0 } == 2
        }
        XCTAssertTrue(warmCompletionsStarted)

        let classifyStart = CFAbsoluteTimeGetCurrent()
        let liveResult = await model.classify(partial("open Safari"))
        let classifyElapsedMs = (CFAbsoluteTimeGetCurrent() - classifyStart) * 1000.0
        guard case .scores = liveResult else {
            return XCTFail("Expected live classify to preempt slow warm-up and succeed; got \(liveResult)")
        }
        XCTAssertLessThan(classifyElapsedMs, 250.0, "Live classify must preempt warm-up instead of queuing behind it")
        await warm.value
        let warmTotalElapsedMs = (CFAbsoluteTimeGetCurrent() - classifyStart) * 1000.0
        XCTAssertLessThan(warmTotalElapsedMs, 250.0, "Preempted warm-up task must exit promptly once cancelled")
        let warmCancelled = await waitUntil { MockDecisionHTTPProtocol.cancelledTasks == 2 }
        XCTAssertTrue(warmCancelled, "Both in-flight warm-up /completion slots must be cancelled to free llama-server slots")
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 1, "Preempting warm-up /completion must preserve cached setup")

        // Live classify warmed both slots, so a subsequent warmUp() is a no-op.
        let countAfterLive = MockDecisionHTTPProtocol.requestCount
        await model.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, countAfterLive)

        // Part A2 (P1 through CloudDecisionSidecarClient): Under a tight logical timeout (250ms),
        // live evaluate() preempts an in-flight 3000ms warmUp() on both slots instead of timing out.
        let clientWarmHits = OSAllocatedUnfairLock(initialState: 0)
        MockDecisionHTTPProtocol.reset { request in
            if request.url.path == "/completion",
               let body = (try? JSONSerialization.jsonObject(with: request.bodyData)) as? [String: Any],
               let prompt = body["prompt"] as? String,
               prompt.contains(#""user_partial_transcript":"""#) {
                clientWarmHits.withLock { $0 += 1 }
                return Self.gemmaReply(request, delay: 3000)
            }
            return Self.gemmaReply(request)
        }
        let client = gemmaClient(["SKYDIVE_DECISION_TIMEOUT_MS": "250"])
        let clientWarm = Task { await client.warmUp() }
        let clientWarmStarted = await waitUntil { clientWarmHits.withLock { $0 } == 2 }
        XCTAssertTrue(clientWarmStarted)
        let clientEvalStart = CFAbsoluteTimeGetCurrent()
        let rawClientVerdict = await client.evaluate(snapshot: partial("open Safari", chain: "preempt"))
        let clientVerdict = try XCTUnwrap(rawClientVerdict)
        XCTAssertEqual(clientVerdict.outcome, .dispatchEarly)
        await clientWarm.value
        XCTAssertLessThan((CFAbsoluteTimeGetCurrent() - clientEvalStart) * 1000.0, 250.0)
        let clientWarmCancelled = await waitUntil { MockDecisionHTTPProtocol.cancelledTasks == 2 }
        XCTAssertTrue(clientWarmCancelled)
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 1)

        // Part B: Failed warm-up without a live classify leaves slots unwarmed so a later warmUp() retries.
        let retryHits = OSAllocatedUnfairLock(initialState: 0)
        MockDecisionHTTPProtocol.reset { request in
            if request.url.path == "/completion" {
                let hit = retryHits.withLock { count -> Int in
                    count += 1
                    return count
                }
                if hit <= 2 {
                    return .json(statusCode: 500, body: #"{"error":"loading"}"#)
                }
            }
            return Self.gemmaReply(request)
        }
        let retryModel = LlamaGemmaDecisionSidecar(
            config: EnvConfig(values: [:]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        await retryModel.warmUp()
        XCTAssertEqual(retryHits.withLock { $0 }, 2)
        await retryModel.warmUp()
        XCTAssertEqual(retryHits.withLock { $0 }, 4)
        // Third call is now a no-op since retry succeeded on both slots.
        await retryModel.warmUp()
        XCTAssertEqual(retryHits.withLock { $0 }, 4)

        // Part C (P2): Cancelling one concurrent warmUp() waiter returns that waiter promptly without
        // cancelling the shared warm-up flight while another active waiter still awaits it.
        MockDecisionHTTPProtocol.reset { Self.gemmaReply($0, delay: 250) }
        let sharedModel = LlamaGemmaDecisionSidecar(
            config: EnvConfig(values: [:]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        let waiter1 = Task { await sharedModel.warmUp() }
        let sharedStarted = await waitUntil {
            MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/completion" }.count == 2
        }
        XCTAssertTrue(sharedStarted)
        let waiter2 = Task { await sharedModel.warmUp() }
        // Give waiter2 a moment to attach to the shared flight before cancelling only waiter2.
        try? await Task.sleep(nanoseconds: 25_000_000)
        let cancelStart = CFAbsoluteTimeGetCurrent()
        waiter2.cancel()
        await waiter2.value
        let waiter2ExitMs = (CFAbsoluteTimeGetCurrent() - cancelStart) * 1000.0
        XCTAssertLessThan(waiter2ExitMs, 150.0, "Cancelled waiter should return promptly")
        XCTAssertEqual(MockDecisionHTTPProtocol.cancelledTasks, 0, "Shared warm-up must keep running while waiter1 is active")

        await waiter1.value
        XCTAssertEqual(MockDecisionHTTPProtocol.cancelledTasks, 0)
        let sharedCompletions = MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/completion" }
        XCTAssertEqual(sharedCompletions.count, 2)
        // Both slots were warmed by the surviving flight, so a subsequent warmUp() sends zero requests.
        let countAfterShared = MockDecisionHTTPProtocol.requestCount
        await sharedModel.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, countAfterShared)

        // Part D (P2): Cancelling all active waiters cancels the shared warm-up HTTP tasks and allows retry.
        MockDecisionHTTPProtocol.reset { Self.gemmaReply($0, delay: 350) }
        let cancelModel = LlamaGemmaDecisionSidecar(
            config: EnvConfig(values: [:]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        let wA = Task { await cancelModel.warmUp() }
        let inFlight = await waitUntil {
            MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/completion" }.count == 2
        }
        XCTAssertTrue(inFlight)
        let wB = Task { await cancelModel.warmUp() }
        try? await Task.sleep(nanoseconds: 25_000_000)
        wA.cancel()
        await wA.value
        XCTAssertEqual(MockDecisionHTTPProtocol.cancelledTasks, 0, "Last remaining waiter wB keeps flight alive")
        wB.cancel()
        await wB.value
        let bothCancelled = await waitUntil { MockDecisionHTTPProtocol.cancelledTasks == 2 }
        XCTAssertTrue(bothCancelled, "Cancelling the last waiter must abort both warm-up /completion requests")

        MockDecisionHTTPProtocol.reset { Self.gemmaReply($0) }
        await cancelModel.warmUp()
        let retriedSlots = try MockDecisionHTTPProtocol.requests
            .filter { $0.url.path == "/completion" }
            .compactMap { req -> Int? in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: req.bodyData) as? [String: Any])
                return body["id_slot"] as? Int
            }
            .sorted()
        XCTAssertEqual(retriedSlots, [0, 1])

        // Part E: Warm-up never follows HTTP redirects on /completion.
        MockDecisionHTTPProtocol.reset { request in
            if request.url.path == "/completion" {
                return .redirect(location: "https://example.com")
            }
            return Self.gemmaReply(request)
        }
        let redirectModel = LlamaGemmaDecisionSidecar(
            config: EnvConfig(values: [:]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        await redirectModel.warmUp()
        XCTAssertTrue(MockDecisionHTTPProtocol.requests.allSatisfy { $0.url.host == "127.0.0.1" })
    }

    func testGemmaDefaultThreshold078EvaluatesU006AndHoldBoundary() async throws {
        // Direct calibrated score verification at 0.7876 (real utterance u006), 0.78 boundary, and 0.77.
        let scoresToExpect: [(start: Double, cancel: Double, expectedWouldDispatch: Bool, expectedOutcome: CloudDecisionOutcome)] = [
            (0.7876, 0.01, true, .dispatchEarly),
            (0.78, 0.01, true, .dispatchEarly),
            (0.77, 0.01, false, .hold),
            // Cancel threshold remains unchanged at 0.32847715446080833 and overrides a high start score.
            (0.95, 0.32847715446080833, false, .cancelOrCorrection),
            (0.95, 0.32, true, .dispatchEarly),
        ]
        for (idx, tc) in scoresToExpect.enumerated() {
            let config = EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
            ])
            XCTAssertEqual(config.gemmaDecisionThreshold, 0.78, accuracy: 1e-12)
            XCTAssertEqual(config.cloudDecisionMode, .active)
            let fake = FakeLocalDecision { _ in .scores(start: tc.start, cancel: tc.cancel) }
            let client = CloudDecisionSidecarClient(
                config: config,
                localModel: fake,
                protocolClasses: [MockDecisionHTTPProtocol.self],
                headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
            )
            let clientThreshold = await client.gemmaThreshold
            XCTAssertEqual(clientThreshold, 0.78, accuracy: 1e-12)
            let rawResult = await client.evaluate(snapshot: partial("utterance \(idx)", chain: "c\(idx)"))
            let result = try XCTUnwrap(rawResult)
            XCTAssertEqual(result.mode, .active)
            XCTAssertEqual(result.wouldDispatch, tc.expectedWouldDispatch, "start=\(tc.start), cancel=\(tc.cancel)")
            XCTAssertEqual(result.outcome, tc.expectedOutcome, "start=\(tc.start), cancel=\(tc.cancel)")
        }

        // End-to-end verification through LlamaGemmaDecisionSidecar calibration (raw -> calibrated 0.7876 vs 0.77).
        MockDecisionHTTPProtocol.reset { request in
            let text = String(decoding: request.bodyData, as: UTF8.self)
            let rawStart = text.contains("u006") ? 0.9396026576399522 : 0.8889821089356532
            return Self.gemmaReply(request, start: rawStart, cancel: 1e-8)
        }
        let e2eClient = gemmaClient()
        let rawU006 = await e2eClient.evaluate(snapshot: partial("u006 real utterance", chain: "e2e-u006"))
        let u006Result = try XCTUnwrap(rawU006)
        XCTAssertEqual(try XCTUnwrap(u006Result.canStartNow), 0.7876, accuracy: 1e-6)
        XCTAssertTrue(u006Result.wouldDispatch)
        XCTAssertEqual(u006Result.outcome, .dispatchEarly)

        let rawHold = await e2eClient.evaluate(snapshot: partial("below knee utterance", chain: "e2e-hold"))
        let holdResult = try XCTUnwrap(rawHold)
        XCTAssertEqual(try XCTUnwrap(holdResult.canStartNow), 0.77, accuracy: 1e-6)
        XCTAssertFalse(holdResult.wouldDispatch)
        XCTAssertEqual(holdResult.outcome, .hold)
    }

    func testGemmaDecisionThresholdEnvOverrideAndCloudIsolation() async throws {
        // 1. Valid SKYDIVE_GEMMA_DECISION_THRESHOLD overrides local Gemma start threshold without touching cloud threshold.
        let lowerConfig = EnvConfig(values: [
            "SKYDIVE_DECISION_BACKEND": "local",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_GEMMA_DECISION_THRESHOLD": "0.72",
        ])
        XCTAssertEqual(lowerConfig.gemmaDecisionThreshold, 0.72, accuracy: 1e-12)
        XCTAssertEqual(lowerConfig.decisionThreshold, EnvConfig.defaultDecisionThreshold, accuracy: 1e-12)
        XCTAssertEqual(lowerConfig.cloudDecisionMode, .active)

        let lowerClient = CloudDecisionSidecarClient(
            config: lowerConfig,
            localModel: FakeLocalDecision { snapshot in
                let score = snapshot.combinedText.contains("above") ? 0.75 : 0.71
                return .scores(start: score, cancel: 0.01)
            },
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
        let rawAboveLower = await lowerClient.evaluate(snapshot: partial("above 0.72", chain: "low-1"))
        let aboveLower = try XCTUnwrap(rawAboveLower)
        let rawBelowLower = await lowerClient.evaluate(snapshot: partial("below 0.72", chain: "low-2"))
        let belowLower = try XCTUnwrap(rawBelowLower)
        XCTAssertTrue(aboveLower.wouldDispatch)
        XCTAssertEqual(aboveLower.outcome, .dispatchEarly)
        XCTAssertFalse(belowLower.wouldDispatch)
        XCTAssertEqual(belowLower.outcome, .hold)

        let stricterConfig = EnvConfig(values: [
            "SKYDIVE_DECISION_BACKEND": "local",
            "SKYDIVE_GEMMA_DECISION_THRESHOLD": " 0.85 ",
        ])
        XCTAssertEqual(stricterConfig.gemmaDecisionThreshold, 0.85, accuracy: 1e-12)
        let stricterClient = CloudDecisionSidecarClient(
            config: stricterConfig,
            localModel: FakeLocalDecision { _ in .scores(start: 0.7876, cancel: 0.01) },
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
        let rawBlockedByOverride = await stricterClient.evaluate(snapshot: partial("u006 under 0.85", chain: "strict-1"))
        let blockedByOverride = try XCTUnwrap(rawBlockedByOverride)
        XCTAssertFalse(blockedByOverride.wouldDispatch)
        XCTAssertEqual(blockedByOverride.outcome, .hold)

        // 2. Invalid / blank / non-finite / out-of-range values safely default to 0.78.
        for bad in ["", "   ", "abc", "nan", "NaN", "inf", "-inf", "-0.1", "0", "0.0", "1", "1.0", "1.5"] {
            let cfg = EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local",
                "SKYDIVE_GEMMA_DECISION_THRESHOLD": bad,
            ])
            XCTAssertEqual(cfg.gemmaDecisionThreshold, 0.78, accuracy: 1e-12, "Expected default 0.78 for '\(bad)'")
        }

        // 3. Cloud SKYDIVE_DECISION_THRESHOLD and local Gemma SKYDIVE_GEMMA_DECISION_THRESHOLD stay strictly isolated.
        MockDecisionHTTPProtocol.reset { _ in
            .json(
                statusCode: 200,
                body: #"{"model":"microsoft-decision-1.1","answers":{"can_start_now":{"type":"noul","noul":0.80},"is_cancel_or_correction":{"type":"noul","noul":0.01}}}"#
            )
        }
        let cloudWithGemmaEnv = EnvConfig(values: [
            "SKYDIVE_DECISION_BACKEND": "cloud",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_DEPLOYMENT": "test-decision",
            "SKYDIVE_DECISION_ENDPOINT": "https://unit.test",
            "SKYDIVE_GEMMA_DECISION_THRESHOLD": "0.50",
        ])
        XCTAssertEqual(cloudWithGemmaEnv.decisionThreshold, 0.85, accuracy: 1e-12)
        let cloudClient = CloudDecisionSidecarClient(
            config: cloudWithGemmaEnv,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { ["api-key": "test"] }
        )
        let rawCloudResult = await cloudClient.evaluate(snapshot: partial("cloud isolation check", chain: "cloud-iso"))
        let cloudResult = try XCTUnwrap(rawCloudResult)
        XCTAssertFalse(cloudResult.wouldDispatch, "SKYDIVE_GEMMA_DECISION_THRESHOLD must not lower cloud's 0.85 threshold")
        XCTAssertEqual(cloudResult.outcome, .hold)

        let gemmaWithCloudEnv = EnvConfig(values: [
            "SKYDIVE_DECISION_BACKEND": "local",
            "SKYDIVE_DECISION_THRESHOLD": "0.95",
        ])
        XCTAssertEqual(gemmaWithCloudEnv.decisionThreshold, 0.95, accuracy: 1e-12)
        XCTAssertEqual(gemmaWithCloudEnv.gemmaDecisionThreshold, 0.78, accuracy: 1e-12)
        let gemmaIsoClient = CloudDecisionSidecarClient(
            config: gemmaWithCloudEnv,
            localModel: FakeLocalDecision { _ in .scores(start: 0.7876, cancel: 0.01) },
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
        let rawGemmaIsoResult = await gemmaIsoClient.evaluate(snapshot: partial("gemma isolation check", chain: "gemma-iso"))
        let gemmaIsoResult = try XCTUnwrap(rawGemmaIsoResult)
        XCTAssertTrue(gemmaIsoResult.wouldDispatch, "SKYDIVE_DECISION_THRESHOLD must not alter Gemma's 0.78 threshold")
        XCTAssertEqual(gemmaIsoResult.outcome, .dispatchEarly)
    }

    func testLocalModesAndInvalidBackendNeverUseCloud() async {
        MockDecisionHTTPProtocol.reset()
        let startScores = LocalDecision.scores(start: 0.92, cancel: 0.01)
        let holdScores = LocalDecision.scores(start: 0.42, cancel: 0.01)
        let cancelScores = LocalDecision.scores(start: 0.92, cancel: 0.45)
        let cases: [(String, String?, LocalDecision, CloudDecisionOutcome?)] = [
            ("local", "off", startScores, nil),
            ("local", "shadow", startScores, nil),
            ("local", nil, startScores, .dispatchEarly),
            ("local", "active", startScores, .dispatchEarly),
            ("local", "active", holdScores, .hold),
            ("local", "active", cancelScores, .cancelOrCorrection),
            ("local", "active", .abstain("local_server_unreachable"), .abstain),
            ("gemma_shadow", nil, startScores, nil),
            ("gemma_shadow", "active", startScores, .abstain),
            ("typo", "active", startScores, .abstain),
            ("typo", nil, startScores, nil),
        ]
        for (backend, mode, prediction, outcome) in cases {
            var values = [
                "SKYDIVE_DECISION_BACKEND": backend,
                "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
                "SKYDIVE_DECISION_ENDPOINT": "https://unit.test",
            ]
            values["SKYDIVE_CLOUD_DECISION_MODE"] = mode
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            let model = FakeLocalDecision(prewarm: { calls.withLock { $0.append("warm") } }) { _ in
                calls.withLock { $0.append("predict") }
                return prediction
            }
            let client = CloudDecisionSidecarClient(
                config: EnvConfig(values: values), localModel: model,
                protocolClasses: [MockDecisionHTTPProtocol.self],
                headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
            )
            await client.warmUp()
            let result = await client.evaluate(snapshot: partial("Search private phrase"))
            XCTAssertEqual(result?.outcome, outcome, "backend=\(backend), mode=\(String(describing: mode))")
            let expectLocalCalls = backend == "local" && outcome != nil
            XCTAssertEqual(calls.withLock { $0 }, expectLocalCalls ? ["warm", "predict"] : [])
            guard let result else { continue }
            XCTAssertEqual(result.telemetryFields["backend"] as? String, backend == "local" ? "local" : "invalid")
            XCTAssertFalse(String(describing: result.telemetryFields).contains("private phrase"))
            if outcome == .abstain {
                XCTAssertNil(result.canStartNow)
                XCTAssertNil(result.isCancelOrCorrection)
                XCTAssertEqual(result.abstainReason, backend == "local" ? "local_server_unreachable" : "invalid_backend")
            } else {
                XCTAssertNotNil(result.canStartNow)
                XCTAssertNotNil(result.isCancelOrCorrection)
            }
        }
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 0)
    }

    func testBlankDecisionBackendUsesCloudDefaults() async {
        MockDecisionHTTPProtocol.reset { _ in .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON) }
        for raw in ["", " \t\n "] {
            let unset = EnvConfig(values: ["SKYDIVE_DECISION_BACKEND": raw])
            XCTAssertEqual(unset.decisionBackend, .cloud)
            XCTAssertEqual(unset.cloudDecisionMode, .off)
            let config = EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": raw,
                "SKYDIVE_DECISION_DEPLOYMENT": "test-decision",
                "SKYDIVE_DECISION_ENDPOINT": "https://unit.test",
            ])
            XCTAssertEqual(config.cloudDecisionMode, .active)
            let client = CloudDecisionSidecarClient(
                config: config, protocolClasses: [MockDecisionHTTPProtocol.self],
                headersProviderOverride: { ["api-key": "test"] }
            )
            let verdict = await client.evaluate(snapshot: partial("Search Bob"))
            XCTAssertEqual(verdict?.backend, .cloud)
            XCTAssertEqual(verdict?.outcome, .dispatchEarly)
        }
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2)
    }

    @MainActor
    func testFastLocalCompletionRetriesOnlyLatestPartialAndHonorsEnd() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let client = CloudDecisionSidecarClient(config: EnvConfig(values: [
            "SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_DECISION_CADENCE_MS": "100",
        ]), localModel: FakeLocalDecision { snapshot in
            seen.withLock { $0.append(snapshot.combinedText) }
            return .scores(start: 0.40, cancel: 0.01)
        })
        let followUps = OSAllocatedUnfairLock(initialState: [String]())
        _ = await client.evaluate(snapshot: partial("Search"))
        _ = await client.evaluate(snapshot: partial("Search Alice"))
        _ = await client.evaluate(snapshot: partial("Search Bob")) { result in
            followUps.withLock { $0.append(result.evaluatedText) }
        }
        XCTAssertEqual(seen.withLock { $0 }, ["Search"])
        let retried = await waitUntil { followUps.withLock { $0 == ["Search Bob"] } }
        XCTAssertTrue(retried)
        _ = await client.evaluate(snapshot: partial("Search Carol"))
        await client.endChain("local")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(seen.withLock { $0 }, ["Search", "Search Bob"])
    }

    @MainActor
    func testLateLocalStartCannotDispatchAfterCancelOrTimeout() async {
        for cancel in [true, false] {
            let gate = AsyncStream<Void>.makeStream()
            let client = CloudDecisionSidecarClient(config: EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_TIMEOUT_MS": cancel ? "850" : "60",
            ]), localModel: FakeLocalDecision { _ in
                for await _ in gate.stream { break }
                return .scores(start: 0.95, cancel: 0.01)
            })
            let task = Task { await client.evaluate(snapshot: partial("Search Bob")) }
            let started = await waitUntil { await client.isPhysicalInFlightForTesting }
            XCTAssertTrue(started)
            if cancel { await client.cancelChain("local") }
            let result = await task.value
            gate.continuation.finish()
            XCTAssertEqual(result?.outcome, .abstain)
            XCTAssertEqual(result?.abstainReason, cancel ? "chain_cancelled" : "timeout")
            let drained = await waitUntil { await !client.isPhysicalInFlightForTesting }
            XCTAssertTrue(drained)
        }
    }

    @MainActor
    func testUncooperativeLocalTimeoutPreservesPhysicalSingleFlight() async {
        for hitHardDeadline in [false, true] {
            let clock = DecisionFakeClock(start: 300)
            let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            let concurrency = OSAllocatedUnfairLock(initialState: (count: 0, peak: 0, started: [String]()))
            let client = CloudDecisionSidecarClient(config: EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_TIMEOUT_MS": "60",
            ]), localModel: FakeLocalDecision { snapshot in
                concurrency.withLock {
                    $0.count += 1
                    $0.peak = max($0.peak, $0.count)
                    $0.started.append(snapshot.combinedText)
                }
                if snapshot.combinedText == "Search Alice" {
                    await withCheckedContinuation { continuation in release.withLock { $0 = continuation } }
                }
                concurrency.withLock { $0.count -= 1 }
                return .scores(start: 0.95, cancel: 0.01)
            }, localHardTimeoutSeconds: hitHardDeadline ? 0.3 : 3, monotonicNowProvider: { clock.now })
            let first = Task { await client.evaluate(snapshot: partial("Search Alice")) }
            let entered = await waitUntil { release.withLock { $0 != nil } }
            XCTAssertTrue(entered)
            let resumeFirst = {
                let gate = release.withLock { stored in
                    let gate = stored
                    stored = nil
                    return gate
                }
                gate?.resume()
            }
            defer { resumeFirst() }
            let firstResult = await first.value
            XCTAssertEqual(firstResult?.outcome, .abstain)
            XCTAssertEqual(firstResult?.abstainReason, "timeout")
            clock.advance(ms: 450)
            let followUps = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
            let pending = await client.evaluate(snapshot: partial("Search Bob")) { result in
                followUps.withLock { $0.append(result) }
            }
            XCTAssertNil(pending)
            if hitHardDeadline {
                let released = await waitUntil { await !client.isPhysicalInFlightForTesting }
                XCTAssertTrue(released)
            }
            XCTAssertTrue(followUps.withLock { $0.isEmpty })
            XCTAssertEqual(concurrency.withLock { $0.started }, ["Search Alice"])
            resumeFirst()
            let delivered = await waitUntil { followUps.withLock { !$0.isEmpty } }
            XCTAssertTrue(delivered)
            XCTAssertEqual(followUps.withLock { $0.map(\.evaluatedText) }, ["Search Bob"])
            XCTAssertEqual(followUps.withLock { $0.map(\.outcome) }, [.dispatchEarly])
            XCTAssertEqual(concurrency.withLock { $0.started }, ["Search Alice", "Search Bob"])
            XCTAssertEqual(concurrency.withLock { $0.peak }, 1)
        }
    }

    @MainActor
    func testLocalGemmaEarlyDispatchLogsCalibratedScoreAndCancelThresholdOverridesIdenticalFinal() async throws {
        MockDecisionHTTPProtocol.reset { Self.gemmaReply($0, start: 0.9999, cancel: 1e-8) }
        let clock = DecisionFakeClock(start: 300)
        let recorder = DecisionResponsesRecorder()
        let url = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            clock: clock,
            telemetryURL: url,
            responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_local")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: false), telemetryUtteranceID: "u_local")
        let dispatched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(dispatched)
        XCTAssertTrue(MockDecisionHTTPProtocol.requests.allSatisfy { $0.url.host == "127.0.0.1" })
        let earlyText = try await recorder.userMessageText(at: 0)
        XCTAssertTrue(earlyText.contains(DesktopSession.livePartialTier2Header))
        XCTAssertTrue(earlyText.contains("Search Bob"))
        session.telemetry.flush()
        let event = try XCTUnwrap(readTelemetryRecords(at: url).first {
            $0["name"] as? String == "voice.early_turn_dispatched"
        })
        XCTAssertEqual(event["backend"] as? String, "local")
        XCTAssertEqual(try XCTUnwrap(event["can_start_now"] as? Double), 0.9093, accuracy: 1e-4)
        let chainID = try XCTUnwrap(event["chain_id"] as? String)
        // Verify a mid-range Gemma cancel score (0.45 >= 0.328477 and < cloud's 0.85) triggers Branch 3 replan!
        let correctionSidecar = CloudDecisionSidecarClient(
            config: EnvConfig(values: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_CLOUD_DECISION_MODE": "active"]),
            localModel: FakeLocalDecision { _ in .scores(start: 0.92, cancel: 0.45) }
        )
        // A dispatched chain no longer starts inference; inject a newer verdict at the callback boundary.
        let verdict = await correctionSidecar.evaluate(snapshot: .init(
            speechChainID: chainID, combinedText: "Search Bob", chainStartedAtMonotonic: 0,
            timestampMonotonic: 1.75, frontmostApp: "Finder"
        ))
        XCTAssertEqual(verdict?.outcome, .cancelOrCorrection)
        session.deliverCloudDecisionForTesting(try XCTUnwrap(verdict))
        clock.advance(ms: 450)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_local")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true), telemetryUtteranceID: "u_local")
        session.telemetry.flush()
        let handoff = try XCTUnwrap(readTelemetryRecords(at: url).first {
            $0["name"] as? String == "voice.early_turn_final_handoff"
        })
        XCTAssertEqual(handoff["branch"] as? String, "branch3_cancel_replan")
        XCTAssertEqual(handoff["reason"] as? String, "local_cancel_or_correction")
        let replanned = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(replanned)
        XCTAssertTrue(MockDecisionHTTPProtocol.requests.allSatisfy { $0.url.host == "127.0.0.1" })
        await recorder.handle(at: 1)?.yieldSSE(sseCompletedPayload(responseID: "resp_local_correction", deltas: ["stop\n"]))
        await recorder.handle(at: 1)?.finish()
    }

    @MainActor
    func testOlderLocalCorrectionCannotUndoNewerEarlyDispatchOnIdenticalFinal() async throws {
        try await assertOlderCorrectionCannotUndoNewerEarlyDispatch(backend: .local)
    }

    @MainActor
    func testOlderCloudCorrectionCannotUndoNewerEarlyDispatchOnIdenticalFinal() async throws {
        try await assertOlderCorrectionCannotUndoNewerEarlyDispatch(backend: .cloud)
    }

    @MainActor
    private func assertOlderCorrectionCannotUndoNewerEarlyDispatch(backend: EnvConfig.DecisionBackend) async throws {
        MockDecisionHTTPProtocol.reset { request in
            if String(decoding: request.bodyData, as: UTF8.self).contains("Search Alice") {
                let correction = Self.verifiedCanStartResponseJSON.replacingOccurrences(of: "0.0002", with: "0.99")
                return .json(statusCode: 200, body: correction, delayMs: 450)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 300)
        let recorder = DecisionResponsesRecorder()
        let url = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": backend.rawValue],
            localModel: FakeLocalDecision { snapshot in
                if snapshot.combinedText == "Search Alice" {
                    entered.withLock { $0 = true }
                    for await _ in release.stream { break }
                    return .scores(start: 0.90, cancel: 0.50)
                }
                return .scores(start: 0.95, cancel: 0.01)
            }, clock: clock, telemetryURL: url, responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening
        let uid = "u_local_revised"
        let revised = "Search Bob"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: uid)
        let evaluatingFirst = await waitUntil {
            backend == .local ? entered.withLock { $0 } : MockDecisionHTTPProtocol.postRequests.count == 1
        }
        XCTAssertTrue(evaluatingFirst)
        clock.advance(ms: 450)
        session.dispatchEventForTesting(.userTranscript(revised, isFinal: false), telemetryUtteranceID: uid)
        await session.awaitCloudDecisionEvaluationForTesting()
        release.continuation.finish()
        let delivered = await waitUntil {
            session.telemetry.flush()
            let ticks = try? self.readTelemetryRecords(at: url).filter { $0["name"] as? String == "voice.cloud_decision_tick" }
            return ticks?.count == 2
        }
        XCTAssertTrue(delivered)
        let ticks = try readTelemetryRecords(at: url).filter { $0["name"] as? String == "voice.cloud_decision_tick" }
        XCTAssertEqual(ticks.compactMap { $0["outcome"] as? String }, ["cancel_or_correction", "dispatch_early"])
        let requested = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(requested)
        let earlyText = try await recorder.userMessageText(at: 0)
        XCTAssertTrue(earlyText.contains(revised))
        let first = await recorder.handle(at: 0)
        let stream = try XCTUnwrap(first)

        // Preserve defensive coverage of the `result.elapsedMs > early.decisionElapsedMs` guard:
        // even if an older correction verdict (`elapsedMs = 1300 < 1750`) arrives after `dispatch_early`,
        // it must never undo the newer early dispatch on an identical Final.
        if let chainID = session.speechChainTracker.activeChain?.chainID {
            let lateOlderCorrection = CloudDecisionResult(
                backend: backend,
                evaluationSequence: 1,
                speechChainID: chainID,
                evaluatedText: "Search Alice",
                mode: .active,
                outcome: .cancelOrCorrection,
                canStartNow: 0.90,
                isCancelOrCorrection: backend == .cloud ? 0.99 : 0.50,
                wouldDispatch: false,
                elapsedMs: 1300,
                deltaChars: 12,
                latencyMs: 10,
                networkProtocol: nil,
                connectionReused: nil,
                abstainReason: nil
            )
            session.deliverCloudDecisionForTesting(lateOlderCorrection)
        }

        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
        session.dispatchEventForTesting(.userTranscript(revised, isFinal: true), telemetryUtteranceID: uid)
        session.telemetry.flush()
        let handoff = try readTelemetryRecords(at: url).first { $0["name"] as? String == "voice.early_turn_final_handoff" }
        XCTAssertEqual(handoff?["branch"] as? String, "identical_noop")
        await stream.yieldSSE(sseCompletedPayload(responseID: "resp_local_revised", deltas: ["stop\n"]))
        await stream.finish()
        let finished = await waitUntil { state.phase == .listening }
        XCTAssertTrue(finished)
        let count = await recorder.requestCount()
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testLocalHoldCancelAndUnavailableServerNeverFalseDispatchAndFallBackToFinal() async throws {
        for (outcome, start, cancel, unreachable) in [
            ("hold", 0.85, 1e-8, false),
            ("cancel_or_correction", 0.9999, 1.0, false),
            ("abstain", 0.9999, 1e-8, true),
        ] {
            MockDecisionHTTPProtocol.reset { request in
                if unreachable { return .unreachable }
                return Self.gemmaReply(request, start: start, cancel: cancel)
            }
            try await assertFinalOnly(
                backend: "local",
                outcome: outcome,
                reason: unreachable ? "local_server_unreachable" : nil
            )
            XCTAssertTrue(MockDecisionHTTPProtocol.requests.allSatisfy { $0.url.host == "127.0.0.1" })
        }
    }

    @MainActor
    private func assertFinalOnly(backend: String, outcome: String = "abstain", reason: String?) async throws {
        let clock = DecisionFakeClock(start: 300)
        let recorder = DecisionResponsesRecorder()
        let url = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": backend],
            clock: clock, telemetryURL: url, responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening
        let uid = "u_local_ineligible"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: false), telemetryUtteranceID: uid)
        await session.awaitCloudDecisionEvaluationForTesting()
        session.telemetry.flush()
        let tick = try XCTUnwrap(readTelemetryRecords(at: url).first { $0["name"] as? String == "voice.cloud_decision_tick" })
        XCTAssertEqual(tick["backend"] as? String, backend)
        XCTAssertEqual(tick["outcome"] as? String, outcome)
        XCTAssertEqual(tick["abstain_reason"] as? String, reason)
        XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
        let countBeforeFinal = await recorder.requestCount()
        XCTAssertEqual(countBeforeFinal, 0)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
        session.dispatchEventForTesting(.userTranscript("Search Bob in Contacts", isFinal: true), telemetryUtteranceID: uid)
        let requested = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(requested)
        let text = try await recorder.userMessageText(at: 0)
        XCTAssertTrue(text.contains("Search Bob in Contacts"))
        XCTAssertFalse(text.contains(DesktopSession.livePartialTier2Header))
        let first = await recorder.handle(at: 0)
        let stream = try XCTUnwrap(first)
        await stream.yieldSSE(sseCompletedPayload(responseID: "resp_local_ineligible", deltas: ["stop\n"]))
        await stream.finish()
        let finished = await waitUntil { state.phase == .listening }
        XCTAssertTrue(finished)
        let count = await recorder.requestCount()
        XCTAssertEqual(count, 1)
    }

    // MARK: - 1. EnvConfig Defaults & Endpoint Derivation

    func testEnvConfigCloudDecisionDefaultsAndEndpointDerivation() {
        let empty = EnvConfig(values: [:])
        XCTAssertEqual(empty.cloudDecisionMode, .off, "Unconfigured deployment must default mode to off")
        XCTAssertEqual(empty.decisionDeployment, "ms-decision-1-1")
        XCTAssertEqual(empty.decisionMinElapsedMs, 1200.0, accuracy: 1e-6)
        XCTAssertEqual(empty.decisionCadenceMs, 400.0, accuracy: 1e-6)
        XCTAssertEqual(empty.decisionThreshold, 0.85, accuracy: 1e-6)
        XCTAssertEqual(empty.decisionTimeoutMs, 850.0, accuracy: 1e-6)

        let withDeployment = EnvConfig(values: ["SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1"])
        XCTAssertEqual(withDeployment.cloudDecisionMode, .active, "Configured deployment without explicit mode defaults to active")

        let localDefault = EnvConfig(values: ["SKYDIVE_DECISION_BACKEND": "local"])
        XCTAssertEqual(localDefault.decisionBackend, .local)
        XCTAssertEqual(localDefault.cloudDecisionMode, .active, "Local backend without explicit mode defaults to active")

        let removedShadow = EnvConfig(values: [
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_CLOUD_DECISION_MODE": "shadow",
        ])
        XCTAssertEqual(removedShadow.cloudDecisionMode, .off, "Removed shadow mode must fail closed to off")

        let removedGemmaShadow = EnvConfig(values: ["SKYDIVE_DECISION_BACKEND": "gemma_shadow"])
        XCTAssertEqual(removedGemmaShadow.decisionBackend, .invalid, "Removed gemma_shadow backend must parse as invalid")
        XCTAssertEqual(removedGemmaShadow.cloudDecisionMode, .off)

        let active = EnvConfig(values: ["SKYDIVE_CLOUD_DECISION_MODE": "active"])
        XCTAssertEqual(active.cloudDecisionMode, .active)
        XCTAssertEqual(active.decisionDeployment, "ms-decision-1-1")

        // Derived host conversion from `.openai.azure.com` & `.cognitiveservices.azure.com` -> `.services.ai.azure.com`
        let fromOpenAI = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.openai.azure.com/"])
        XCTAssertEqual(
            CloudDecisionSidecarClient.resolveEndpointURL(config: fromOpenAI)?.absoluteString,
            "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        )
        let fromCogSvc = EnvConfig(values: [
            "SKYDIVE_RESPONSES_ENDPOINT": "https://chaoqun-skydive-jpe.cognitiveservices.azure.com/openai/v1/responses"
        ])
        XCTAssertEqual(
            CloudDecisionSidecarClient.resolveEndpointURL(config: fromCogSvc)?.absoluteString,
            "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        )

        // Explicit `SKYDIVE_DECISION_ENDPOINT` honored verbatim (host not rewritten).
        let explicitHost = EnvConfig(values: ["SKYDIVE_DECISION_ENDPOINT": "https://custom-proxy.internal:8443"])
        XCTAssertEqual(
            CloudDecisionSidecarClient.resolveEndpointURL(config: explicitHost)?.absoluteString,
            "https://custom-proxy.internal:8443/providers/microsoft/v1/systemone"
        )
        let explicitFull = EnvConfig(values: [
            "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        ])
        XCTAssertEqual(
            CloudDecisionSidecarClient.resolveEndpointURL(config: explicitFull)?.absoluteString,
            "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        )
    }

    // MARK: - 2. Mock HTTP Payload Shape, Noul Decoding, Validation & Privacy-Safe Telemetry

    func testMockHTTPSystemOnePayloadNoulDecodingValidationAndPrivacySafeTelemetry() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 100.0)
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.openai.azure.com/",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_DECISION_API_KEY": "secret-decision-key",
        ])
        let client = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )

        let secretTranscript = "打开 Safari 搜一下明天的天气，然后"
        let result = await client.evaluate(snapshot: .init(
            speechChainID: "chain_wire_1",
            combinedText: secretTranscript,
            chainStartedAtMonotonic: 98.5,
            timestampMonotonic: 100.0,
            frontmostApp: "Microsoft Teams",
            activeTurnStatus: "idle"
        ))

        let verdict = try XCTUnwrap(result)
        XCTAssertEqual(verdict.outcome, .dispatchEarly)
        XCTAssertTrue(verdict.wouldDispatch)
        XCTAssertEqual(verdict.canStartNow ?? -1, 0.9965, accuracy: 1e-6)
        XCTAssertEqual(verdict.isCancelOrCorrection ?? -1, 0.0002, accuracy: 1e-6)

        // Verify wire request shape.
        let post = try XCTUnwrap(MockDecisionHTTPProtocol.postRequests.first)
        XCTAssertEqual(
            post.url.absoluteString,
            "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        )
        XCTAssertEqual(post.headers["api-key"], "secret-decision-key")
        let bodyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: post.bodyData) as? [String: Any])
        XCTAssertEqual(bodyObj["model"] as? String, "ms-decision-1-1")
        let stateObj = try XCTUnwrap(bodyObj["state"] as? [String: Any])
        XCTAssertEqual(stateObj["user_partial_transcript"] as? String, secretTranscript)
        XCTAssertEqual(stateObj["frontmost_app"] as? String, "Microsoft Teams")
        XCTAssertEqual(stateObj["active_turn_status"] as? String, "idle")
        let questions = try XCTUnwrap(bodyObj["questions"] as? [String: Any])
        let qStart = try XCTUnwrap(questions["can_start_now"] as? [String: Any])
        let qCancel = try XCTUnwrap(questions["is_cancel_or_correction"] as? [String: Any])
        XCTAssertEqual(qStart["type"] as? String, "noul")
        XCTAssertEqual(qCancel["type"] as? String, "noul")
        let criteria = try XCTUnwrap(qStart["criteria"] as? [String: String])
        for example in ["打开 Teams 然后", "去 Chrome 搜一下", "帮我开一局 2048", "打开微信找", "open an app"] {
            XCTAssertTrue(criteria["true"]?.contains(example) == true, example)
        }
        for example in ["呃", "帮我", "打开", "然后", "incomplete"] {
            XCTAssertTrue(criteria["false"]?.contains(example) == true, example)
        }
        let cancelCriteria = try XCTUnwrap(qCancel["criteria"] as? [String: String])
        XCTAssertTrue(cancelCriteria["true"]?.contains("别发") == true)

        // Verify privacy-safe telemetry NEVER contains raw transcript text.
        let telemetryJSON = try String(
            decoding: JSONSerialization.data(withJSONObject: verdict.telemetryFields),
            as: UTF8.self
        )
        XCTAssertFalse(telemetryJSON.contains("Safari"), "Telemetry must NEVER leak raw transcript text")
        XCTAssertFalse(telemetryJSON.contains("天气"), "Telemetry must NEVER leak raw transcript text")
        XCTAssertEqual(verdict.telemetryFields["chain_id"] as? String, "chain_wire_1")
        XCTAssertEqual(verdict.telemetryFields["would_dispatch"] as? Bool, true)

        // Malformed / out-of-range noul scores must abstain cleanly.
        XCTAssertNil(CloudDecisionSidecarClient.decodeScores(from: Data("{\"answers\":{\"can_start_now\":{\"type\":\"noul\",\"noul\":1.5},\"is_cancel_or_correction\":{\"type\":\"noul\",\"noul\":0.0}}}".utf8)))
        XCTAssertNil(CloudDecisionSidecarClient.decodeScores(from: Data("{\"answers\":{\"can_start_now\":{\"type\":\"noul\",\"noul\":-0.1},\"is_cancel_or_correction\":{\"type\":\"noul\",\"noul\":0.0}}}".utf8)))
        XCTAssertNil(CloudDecisionSidecarClient.decodeScores(from: Data("{\"answers\":{\"can_start_now\":{\"type\":\"noul\",\"noul\":true},\"is_cancel_or_correction\":{\"type\":\"noul\",\"noul\":0.0}}}".utf8)))
        XCTAssertNil(CloudDecisionSidecarClient.decodeScores(from: Data("{\"answers\":{\"can_start_now\":{\"type\":\"choice\",\"noul\":0.9},\"is_cancel_or_correction\":{\"type\":\"noul\",\"noul\":0.0}}}".utf8)))
    }

    // MARK: - 3. Strict Redirect Rejection (`allow_redirects=False`)

    func testRedirectIsRejectedWithoutFollowingAndReturnsAbstain() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .redirect(location: "https://evil.example.com/steal-token", statusCode: 302)
        }
        let cfg = EnvConfig(values: [
            "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_API_KEY": "secret-token",
        ])
        let client = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )

        let result = await client.evaluate(snapshot: .init(
            speechChainID: "chain_redirect",
            combinedText: "查一下明天天气然后发给我",
            chainStartedAtMonotonic: 10.0,
            timestampMonotonic: 11.5,
            frontmostApp: "Finder"
        ))
        let verdict = try XCTUnwrap(result)
        XCTAssertEqual(verdict.outcome, .abstain)
        XCTAssertEqual(verdict.abstainReason, "redirect_rejected")
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 1, "Redirect target must NEVER be requested")
        XCTAssertFalse(
            MockDecisionHTTPProtocol.requests.contains { $0.url.host == "evil.example.com" },
            "Bearer/API-key must NEVER leak to redirect host"
        )
    }

    // MARK: - 4. Non-Blocking Logical Timeout with Non-Destructive Connection Shielding

    func testLogicalTimeoutReturnsPromptlyWhileUnderlyingHTTPTaskFinishesWithoutCancel() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 260)
        }
        let cfg = EnvConfig(values: [
            "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_TIMEOUT_MS": "60",
            "SKYDIVE_DECISION_API_KEY": "test-key",
        ])
        let client = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        let result = await client.evaluate(snapshot: .init(
            speechChainID: "chain_timeout",
            combinedText: "查一下明天东京天气然后总结发给我",
            chainStartedAtMonotonic: 10.0,
            timestampMonotonic: 11.5,
            frontmostApp: "Finder"
        ))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let verdict = try XCTUnwrap(result)
        XCTAssertEqual(verdict.outcome, .abstain)
        XCTAssertEqual(verdict.abstainReason, "timeout")
        XCTAssertLessThan(elapsedMs, 180.0, "Logical timeout must return promptly without waiting 260ms")

        // Wait for the shielded HTTP task to finish cleanly (returning its warm HTTP/2 connection to the pool).
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(MockDecisionHTTPProtocol.cancelledTasks, 0, "Logical timeout must NOT cancel the underlying HTTP/2 task")
        XCTAssertEqual(MockDecisionHTTPProtocol.completedResponses, 1, "Shielded HTTP task must finish cleanly to preserve pooled connection")
    }

    // MARK: - 5. Five-Gate Protection (Short Turn, 400ms Cadence, Delta Dedup, Single-Flight, Max-1 Dispatch, Warm-Up)

    func testFiveGatesAndWarmUpLifecycle() async throws {
        let clock = DecisionFakeClock(start: 200.0)
        MockDecisionHTTPProtocol.reset { req in
            if req.method == "GET" {
                return .json(statusCode: 200, body: "")
            }
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if raw.contains("发给我自己") {
                return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 20)
            }
            return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 80)
        }
        let cfg = EnvConfig(values: [
            "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_API_KEY": "test-key",
        ])
        let client = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )

        // Warm-up sends unauthenticated GET /, skips within 120s, and re-warms after 120s idle.
        await client.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 1)
        XCTAssertNil(MockDecisionHTTPProtocol.getRequests.first?.headers["api-key"])
        XCTAssertNil(MockDecisionHTTPProtocol.getRequests.first?.headers["Authorization"])
        await client.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 1, "Warm endpoint within 120s must not re-dial")
        clock.advance(ms: 121_000)
        await client.warmUp()
        XCTAssertEqual(MockDecisionHTTPProtocol.getRequests.count, 2, "Cold endpoint after >=120s idle must re-warm")

        let chainStart = clock.now

        // Gate 1: < 1200ms short turn pays 0 calls.
        clock.advance(ms: 1150)
        let rShort = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "打开 Safari 搜天气",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(rShort)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 0)

        // Gate 2 + 3 + 4: First eligible tick at 1.20s fires call #1 (`hold`, 80ms delay).
        // While call #1 is in flight, rapid partials overwrite pendingSnapshot without raising concurrency > 1.
        clock.advance(ms: 50) // +1200ms
        let followUps = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        async let firstCall = client.evaluate(
            snapshot: .init(
                speechChainID: "c5",
                combinedText: "查一下明天",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onFollowUpResult: { res in followUps.withLock { $0.append(res) } }
        )
        try? await Task.sleep(nanoseconds: 20_000_000)
        // Stale intermediate partial overwritten by latest pending snapshot while wall clock crosses >=400ms cadence.
        clock.advance(ms: 250) // +1450ms
        _ = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        clock.advance(ms: 200) // +1650ms (450ms after call #1 start)
        _ = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东京天气",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        let r1 = await firstCall
        XCTAssertEqual(r1?.outcome, .hold)
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 1, "Single-flight must keep peak concurrency == 1")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2, "Only call #1 and latest pending snapshot should fire")
        XCTAssertEqual(followUps.withLock { $0.count }, 1)

        // Gate 3: < 400ms since last start (+1650 + 250 = +1900ms) -> skipped.
        clock.advance(ms: 250)
        let rTooSoon = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东京天气然后总结",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(rTooSoon)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2)

        // Gate 4: >= 400ms (+2100ms) but only +1 CJK char ("然") -> skipped.
        clock.advance(ms: 200)
        let rTinyDelta = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东京天气然",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(rTinyDelta)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2)

        // Gate 4 + Gate 5: +>=2 CJK chars ("发给我自己") at +2100ms -> triggers `.dispatchEarly` (call #3).
        let rDispatch = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东京天气，然后发给我自己",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertEqual(rDispatch?.outcome, .dispatchEarly)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 3)

        // Gate 5: Once dispatched, further partials on the same chain fire 0 calls!
        clock.advance(ms: 700)
        let rAfterDispatch = await client.evaluate(snapshot: .init(
            speechChainID: "c5",
            combinedText: "查一下明天东京天气，然后发给我自己说明天早点来",
            chainStartedAtMonotonic: chainStart,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(rAfterDispatch)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 3, "At most 1 early dispatch per chain; polling must stop immediately")
    }

    // MARK: - 6. Cross-UID `u024` + `u025` SpeechChainTracker: Continuous Chain Dispatches Directly to Layer-1 Decision

    @MainActor
    func testCrossUIDU024ToU025InheritsSpeechChainAndDispatchesViaDecisionSidecarWithoutShortCircuit() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 100.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // u024: "打开 Teams" (0.0s .. 0.80s) -> single clause, 0 Decision calls (<1.2s).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u024")
        let initialChainID = try XCTUnwrap(session.speechChainTracker.activeChain?.chainID)
        let initialStartedAt = try XCTUnwrap(session.speechChainTracker.activeChain?.startedAtMonotonic)
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false), telemetryUtteranceID: "u024")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u024")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 0)

        // 91ms breath pause -> u025 starts! Must inherit SAME chainID and SAME startedAtMonotonic clock!
        clock.advance(ms: 91)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u025")
        XCTAssertEqual(session.speechChainTracker.activeChain?.chainID, initialChainID, "u025 within <=1200ms must inherit u024 speechChainID")
        XCTAssertEqual(
            session.speechChainTracker.activeChain?.startedAtMonotonic ?? -1,
            initialStartedAt,
            accuracy: 1e-6,
            "u025 must NOT reset chainStartedAt monotonic clock"
        )

        // u024 Final ("打开 Teams") arrives while u025 is speaking -> deferred into unactedVoiceBuffer + chain.
        clock.advance(ms: 60)
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: true), telemetryUtteranceID: "u024")

        // u025 live partial at t+1251ms (>= 1200ms!): Decision sidecar MUST NOT be short-circuited
        // and directly dispatches the early planner turn with combined u024+u025 text!
        clock.advance(ms: 300) // total elapsed = 1251ms >= 1200ms
        session.dispatchEventForTesting(.userTranscript("给我自己发一条消息", isFinal: false), telemetryUtteranceID: "u025")
        let dispatched = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(dispatched, "Cross-UID u024+u025 must dispatch directly via Decision sidecar without any local short-circuit")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)
        let earlyBody = try await responsesRecorder.userMessageText(at: 0)
        XCTAssertTrue(earlyBody.contains(DesktopSession.livePartialTier2Header))
        XCTAssertTrue(earlyBody.contains("打开 Teams"))
        XCTAssertTrue(earlyBody.contains("给我自己发一条消息"))

        // Further u025 partial on the same chain must NOT trigger a duplicate Decision call.
        clock.advance(ms: 550)
        session.dispatchEventForTesting(.userTranscript("给我自己发一条消息说明天早一点来", isFinal: false), telemetryUtteranceID: "u025")
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)

        // u025 additive Final queues Branch 2 continuation onto the running early turn.
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.userTranscript("给我自己发一条消息说明天早一点来", isFinal: true), telemetryUtteranceID: "u025")
        await h1.yieldSSE(sseCompletedPayload(responseID: "resp_u024_u025_1", deltas: ["stop\n"]))
        await h1.finish()
        let continued = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(continued)
        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertTrue(req2Text.contains("明天早一点来"))
    }

    // MARK: - 7. General Compound Utterance & Decision Sidecar Early Dispatch

    @MainActor
    func testComposedSpeculationConsumesOnceAndContinuesOnlyOnAdditiveFinal() async throws {
        for additive in [false, true] {
            let clock = DecisionFakeClock(start: 100)
            let recorder = DecisionResponsesRecorder()
            let url = makeTelemetryFile()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_CLOUD_DECISION_MODE": "off",
                           "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                clock: clock, telemetryURL: url, responsesRecorder: recorder
            )
            defer {
                session.interrupt(playCue: false)
                cleanup()
                try? FileManager.default.removeItem(at: url)
            }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "first")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "first")
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "last")
            session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true), telemetryUtteranceID: "first")
            let partial = "切到明天"
            let final = additive ? "切到明天，然后查看下午的安排" : partial
            session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: "last")
            let original = session.unactedVoiceBuffer
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "last")
            let started = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(started)
            XCTAssertEqual(original.retainedUtteranceIDs, ["first"])
            XCTAssertEqual(session.unactedVoiceBuffer, original)
            let prefix = try await recorder.userMessageText(at: 0)
            XCTAssertTrue(prefix.contains("[Earlier unexecuted voice]: 打开日历\n[Latest voice]: \(partial)"))
            // A late admitted Partial refreshes the inactivity anchor, not the speculative prompt.
            clock.advance(ms: 250)
            session.dispatchEventForTesting(.stablePartialTranscript(partial), telemetryUtteranceID: "last")
            XCTAssertNotEqual(session.unactedVoiceBuffer.lastActivityAt, original.lastActivityAt)
            XCTAssertEqual(session.unactedVoiceBuffer.entries, original.entries)
            let raw = await recorder.handle(at: 0)
            let first = try XCTUnwrap(raw)
            session.dispatchEventForTesting(.userTranscript(final, isFinal: true), telemetryUtteranceID: "last")
            let adopted = await waitUntil { session.unactedVoiceBuffer.isEmpty && !session.hasPendingSpeculativeTurnForTesting }
            XCTAssertTrue(adopted)
            let countBeforeDone = await recorder.requestCount()
            XCTAssertEqual(countBeforeDone, 1)
            await first.yieldSSE(sseCompletedPayload(responseID: "resp_prefix", deltas: ["stop\n"]))
            await first.finish()
            if additive {
                let continued = await waitUntil { await recorder.requestCount() == 2 }
                XCTAssertTrue(continued)
                let body = try await recorder.decodedBody(at: 1)
                let text = try await recorder.userMessageText(at: 1)
                XCTAssertEqual(body["previous_response_id"] as? String, "resp_prefix")
                XCTAssertTrue(text.contains(DesktopSession.earlyTurnCompletedContinuationHeader(earlierPartial: partial)))
                XCTAssertTrue(text.contains("[Earlier unexecuted voice]: 打开日历\n[Latest voice]: \(final)"))
                XCTAssertEqual(text.components(separatedBy: "打开日历").count, 2)
                let rawSecond = await recorder.handle(at: 1)
                let second = try XCTUnwrap(rawSecond)
                await second.yieldSSE(sseCompletedPayload(responseID: "resp_tail", deltas: ["stop\n"]))
                await second.finish()
            }
            let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(done)
            let total = await recorder.requestCount()
            XCTAssertEqual(total, additive ? 2 : 1)
            session.telemetry.flush()
            let records = try readTelemetryRecords(at: url)
            let starts = records.filter { $0["name"] as? String == "turn.start" }
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(starts.first?["utterance_ids"] as? [String], ["first", "last"])
            XCTAssertEqual(records.filter { $0["name"] as? String == "turn.end" }.count, 1)
            let hits = records.filter { $0["name"] as? String == "speculative.outcome" }
            XCTAssertEqual(hits.count, 1)
            XCTAssertEqual(hits.first?["hit"] as? Bool, true)
            XCTAssertEqual(hits.first?["promotion_kind"] as? String, additive ? "tail_append" : "exact")
        }
    }

    @MainActor
    func testInterruptedPromotedAppendNeverResurfacesInNextTurn() async throws {
        let recorder = DecisionResponsesRecorder()
        let url = makeTelemetryFile()
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_CLOUD_DECISION_MODE": "off",
                       "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
            clock: DecisionFakeClock(start: 100), telemetryURL: url, responsesRecorder: recorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
            try? FileManager.default.removeItem(at: url)
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "cancel")
        session.dispatchEventForTesting(.userTranscript("Open Notes", isFinal: false), telemetryUtteranceID: "cancel")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "cancel")
        let started = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(started)
        session.dispatchEventForTesting(.userTranscript("Open Notes then start a draft", isFinal: true), telemetryUtteranceID: "cancel")
        let promoted = await waitUntil {
            session.telemetry.flush()
            return (try? self.readTelemetryRecords(at: url))?.contains { $0["promotion_kind"] as? String == "tail_append" } == true
        }
        XCTAssertTrue(promoted)
        session.interrupt(playCue: false)
        session.submitTextPrompt("Fresh question")
        let nextSent = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(nextSent)
        let text = try await recorder.userMessageText(at: 1)
        XCTAssertTrue(text.contains("Fresh question"))
        XCTAssertFalse(text.contains("start a draft"))
        let raw = await recorder.handle(at: 1)
        let next = try XCTUnwrap(raw)
        await next.yieldSSE(sseCompletedPayload(responseID: "resp_new", deltas: ["stop\n"]))
        await next.finish()
        let finished = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(finished)
        let total = await recorder.requestCount()
        XCTAssertEqual(total, 2, "Stopping the new turn must not flush an old additive continuation")
    }

    // Hold only the POST (never warmup) until the test has delivered speechStopped.
    private func gatePositiveDecision() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        MockDecisionHTTPProtocol.reset { request in
            if request.method == "POST", gate.wait(timeout: .now() + 2) == .timedOut {
                return .json(statusCode: 503, body: "{}")
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        return gate
    }

    @MainActor
    func testInFlightDecisionAfterStopWinsOnlyWithoutSpeculation() async throws {
        for speculate in [false, true] {
            let gate = gatePositiveDecision()
            let clock = DecisionFakeClock(start: 100)
            let recorder = DecisionResponsesRecorder()
            let url = makeTelemetryFile()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": speculate ? "1" : "0"],
                clock: clock, telemetryURL: url, responsesRecorder: recorder
            )
            defer {
                session.interrupt(playCue: false)
                cleanup()
                try? FileManager.default.removeItem(at: url)
            }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening
            let partial = "查一下明天东京的天气"
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "late")
            clock.advance(ms: 1300)
            session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: "late")
            let posted = await waitUntil { !MockDecisionHTTPProtocol.postRequests.isEmpty }
            XCTAssertTrue(posted)
            XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "late")
            XCTAssertEqual(session.hasPendingSpeculativeTurnForTesting, speculate)
            gate.signal()
            let verdictReturned = await waitUntil {
                session.telemetry.flush()
                return (try? self.readTelemetryRecords(at: url))?.contains {
                    $0["name"] as? String == "voice.cloud_decision_tick" && $0["outcome"] as? String == "dispatch_early"
                } == true
            }
            XCTAssertTrue(verdictReturned, "Exercise the late dispatch verdict, not an abstention")
            let launched = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(launched)
            XCTAssertEqual(session.hasPendingSpeculativeTurnForTesting, speculate)
            XCTAssertEqual(session.hasActiveEarlyPlannerTurnForTesting, !speculate)
            let request = try await recorder.userMessageText(at: 0)
            XCTAssertEqual(request.contains(DesktopSession.livePartialTier2Header), !speculate)
            XCTAssertTrue(session.isSpeechStoppedWatchdogArmedForTesting)
            session.dispatchEventForTesting(.userTranscript(partial, isFinal: true), telemetryUtteranceID: "late")
            XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting)
            let first = await recorder.handle(at: 0)
            let handle = try XCTUnwrap(first)
            await handle.yieldSSE(sseCompletedPayload(responseID: "resp_late", deltas: ["stop\n"]))
            await handle.finish()
            let done = await waitUntil { state.phase == .listening && !session.hasPendingSpeculativeTurnForTesting }
            XCTAssertTrue(done)
            let count = await recorder.requestCount()
            XCTAssertEqual(count, 1)
        }
    }

    @MainActor
    func testPostStopSalvageRetiresMissingFinalWithoutCancellingPlanner() async throws {
        enum Deadline { case watchdog, watchdogAfterStop, asr }
        for deadline in [Deadline.watchdog, .watchdogAfterStop, .asr] {
            let gate = gatePositiveDecision()
            let clock = DecisionFakeClock(start: 100)
            let recorder = DecisionResponsesRecorder()
            let url = makeTelemetryFile()
            let (session, state, cleanup) = try makeSessionFixture(
                clock: clock, telemetryURL: url, responsesRecorder: recorder
            )
            defer {
                session.interrupt(playCue: false)
                cleanup()
                try? FileManager.default.removeItem(at: url)
            }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening
            session.speechStoppedFinalTimeoutSeconds = deadline == .asr ? 5 : 0.75
            let uid = "missing_final"
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: uid)
            clock.advance(ms: 1300)
            session.dispatchEventForTesting(.userTranscript("Search weather", isFinal: false, itemID: "item"), telemetryUtteranceID: uid)
            let posted = await waitUntil { !MockDecisionHTTPProtocol.postRequests.isEmpty }
            XCTAssertTrue(posted)
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: uid)
            gate.signal()
            let sent = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent)
            let first = await recorder.handle(at: 0)
            let handle = try XCTUnwrap(first)
            XCTAssertTrue(session.isEarlyPlannerTurnRunningForTesting)
            XCTAssertTrue(session.isSpeechStoppedWatchdogArmedForTesting)
            XCTAssertTrue(session.isAwaitingVoiceFinalForTesting)
            XCTAssertEqual(session.activeUtteranceIDForTesting, "item")
            let completion = sseCompletedPayload(responseID: "resp_survived", deltas: ["stop\n"])
            if deadline == .watchdogAfterStop {
                await handle.yieldSSE(completion)
                await handle.finish()
                let waiting = await waitUntil { state.phase == .listening && !session.isEarlyPlannerTurnRunningForTesting }
                XCTAssertTrue(waiting)
                XCTAssertTrue(session.hasActiveEarlyPlannerTurnForTesting)
                XCTAssertTrue(session.isSpeechStoppedWatchdogArmedForTesting)
            }
            let phase = state.phase
            let status = state.statusText
            let generation = session.activeResponseGenerationForTesting
            if deadline == .asr {
                session.dispatchEventForTesting(
                    .asrCommitTimedOut(utteranceID: uid, itemID: "item", connectionGeneration: 1),
                    telemetryUtteranceID: uid
                )
            }
            let retired = await waitUntil { !session.isSpeechStoppedWatchdogArmedForTesting }
            XCTAssertTrue(retired)
            XCTAssertFalse(session.isAwaitingVoiceFinalForTesting)
            XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
            XCTAssertNil(session.activeUtteranceIDForTesting)
            XCTAssertNil(session.activeVoiceTelemetryUtteranceIDForTesting)
            XCTAssertNil(session.speechChainTracker.activeChain)
            XCTAssertEqual(session.activeResponseGenerationForTesting, generation)
            XCTAssertEqual(state.phase, phase)
            if deadline != .watchdogAfterStop {
                XCTAssertEqual(state.statusText, status)
                let cancelled = await handle.isTerminated
                XCTAssertFalse(cancelled)
            }
            session.telemetry.flush()
            let timeouts = try readTelemetryRecords(at: url).filter { $0["name"] as? String == "voice.speech_stopped_timeout" }
            XCTAssertEqual(timeouts.count, deadline == .asr ? 0 : 1)
            if deadline != .asr { XCTAssertEqual(timeouts.first?["utterance_id"] as? String, uid) }
            // A tardy Final cannot redirect or resurrect this retired UID.
            session.dispatchEventForTesting(.userTranscript("Search weather and open Notes", isFinal: true, itemID: "item"), telemetryUtteranceID: uid)
            if deadline != .watchdogAfterStop {
                await handle.yieldSSE(completion)
                await handle.finish()
            }
            let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(done)
            let total = await recorder.requestCount()
            XCTAssertEqual(total, 1)
        }
    }

    @MainActor
    func testStoppedRevisionInvalidatesLateDecisionWithoutAnotherCloudCall() async throws {
        let gate = gatePositiveDecision()
        let clock = DecisionFakeClock(start: 100)
        let recorder = DecisionResponsesRecorder()
        let url = makeTelemetryFile()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock, telemetryURL: url, responsesRecorder: recorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
            try? FileManager.default.removeItem(at: url)
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "revised")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "revised")
        let posted = await waitUntil { !MockDecisionHTTPProtocol.postRequests.isEmpty }
        XCTAssertTrue(posted)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "revised")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: false), telemetryUtteranceID: "revised")
        gate.signal()
        let rejected = await waitUntil {
            session.telemetry.flush()
            return (try? self.readTelemetryRecords(at: url))?.contains {
                $0["name"] as? String == "voice.early_turn_stale_verdict_discarded"
            } == true
        }
        XCTAssertTrue(rejected)
        XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
        let requests = await recorder.requestCount()
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)
    }

    @MainActor
    func testPureCloudModeDispatchesEarlyTurnWithTier2LivePartialHeaderAndZeroTier1Mutation() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 300.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_cloud_1")
        clock.advance(ms: 1300) // >= 1200ms
        session.dispatchEventForTesting(
            .userTranscript("打开 Safari 搜一下明天的天气，然后", isFinal: false),
            telemetryUtteranceID: "u_cloud_1"
        )

        let earlyDispatched = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(earlyDispatched, "Cloud Decision active verdict must directly dispatch early planner turn")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)

        let bodyObj = try await responsesRecorder.decodedBody(at: 0)
        let userText = try await responsesRecorder.userMessageText(at: 0)
        XCTAssertTrue(userText.contains(DesktopSession.livePartialTier2Header), "Early turn must include Tier-2 [Live partial ...] header")
        XCTAssertTrue(userText.contains("打开 Safari 搜一下明天的天气，然后"))

        // Verify ZERO Tier-1 system prompt mutation (Tier-1 `instructions` must NOT contain `[Live partial`).
        let tier1Instructions = (bodyObj["instructions"] as? String) ?? ""
        XCTAssertFalse(tier1Instructions.contains("[Live partial"), "Tier-1 system prompt must remain 100% immutable")

        // Verify privacy-safe `voice.cloud_decision_tick` telemetry logged without raw transcript text.
        session.telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let tick = try XCTUnwrap(records.first { ($0["name"] as? String) == "voice.cloud_decision_tick" })
        XCTAssertEqual(tick["outcome"] as? String, "dispatch_early")
        XCTAssertEqual(tick["would_dispatch"] as? Bool, true)
        let tickJSON = try String(decoding: JSONSerialization.data(withJSONObject: tick), as: UTF8.self)
        XCTAssertFalse(tickJSON.contains("Safari"), "voice.cloud_decision_tick must never log raw transcript text")

        // Part B: A general non-app compound utterance also routes through Layer-1 Decision and dispatches an early turn.
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clockB = DecisionFakeClock(start: 350.0)
        let recorderB = DecisionResponsesRecorder()
        let (sessionB, stateB, cleanupB) = try makeSessionFixture(
            clock: clockB,
            responsesRecorder: recorderB
        )
        defer { cleanupB() }
        await sessionB.wireRealtimeEventsForTesting()
        stateB.isVoiceActive = true
        stateB.phase = .listening

        sessionB.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_non_app_1")
        clockB.advance(ms: 1300)
        sessionB.dispatchEventForTesting(
            .userTranscript("查一下明天东京的天气，然后总结一下", isFinal: false),
            telemetryUtteranceID: "u_non_app_1"
        )
        let nonAppDispatched = await waitUntil { await recorderB.requestCount() == 1 }
        XCTAssertTrue(nonAppDispatched, "General non-app compound utterance must trigger Decision early dispatch")
        let userTextB = try await recorderB.userMessageText(at: 0)
        XCTAssertTrue(userTextB.contains(DesktopSession.livePartialTier2Header))
    }

    // MARK: - 8. Branch 1: Early Turn Already Completed -> Continues on `previous_response_id`

    @MainActor
    func testBranch1EarlyTurnAlreadyCompletedContinuesOnPreviousResponseIDWithRemainingInstructions() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 400.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // 1. Trigger early planner turn via Cloud Decision.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_b1")
        clock.advance(ms: 1300)
        let partial = "打开 Safari 搜一下明天的天气，然后"
        session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: "u_b1")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)

        // 2. Complete the early turn cleanly BEFORE Final arrives (commits `previous_response_id = "resp_early_b1"`).
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(sseCompletedPayload(
            responseID: "resp_early_b1",
            deltas: ["ink text1 white 24 200,200:Started weather search\nstop\n"]
        ))
        await h1.finish()
        let completedEarly = await waitUntil { !session.isEarlyPlannerTurnRunningForTesting && session.hasActiveEarlyPlannerTurnForTesting }
        XCTAssertTrue(completedEarly, "Early turn should finish cleanly while awaiting Final for Branch 1")

        // 3. Full Final arrives -> Branch 1 must continue on `previous_response_id = "resp_early_b1"` with Tier-2 header!
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_b1")
        let fullFinal = "打开 Safari 搜一下明天的天气，然后把结果发给我自己"
        session.dispatchEventForTesting(.userTranscript(fullFinal, isFinal: true), telemetryUtteranceID: "u_b1")

        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent, "Branch 1 must dispatch continuation turn for remaining clause")

        let req2Obj = try await responsesRecorder.decodedBody(at: 1)
        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertEqual(
            req2Obj["previous_response_id"] as? String,
            "resp_early_b1",
            "Branch 1 must continue directly on the early turn's committed previous_response_id"
        )
        XCTAssertTrue(
            req2Text.contains("[User finished speaking; earlier partial \"\(partial)\" already started"),
            "Branch 1 must inject Tier-2 early-turn continuation notice"
        )
        XCTAssertTrue(req2Text.contains(fullFinal))
    }

    // MARK: - 9. Branch 2: Running Early Turn + Additive Final Continues Without Cancelling & Identical Final No-Ops

    @MainActor
    func testBranch2RunningEarlyTurnQueuesAdditiveFinalWithoutCancellingAndIdenticalFinalDoesNotDuplicate() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 500.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // Part A: Early turn still in-flight when additive Final arrives -> MUST NOT cancel stream 1!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_b2_add")
        clock.advance(ms: 1300)
        let partial = "查一下明天东京的天气，然后"
        session.dispatchEventForTesting(.userTranscript(partial, isFinal: false), telemetryUtteranceID: "u_b2_add")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        // Deliver additive Final while Stream 1 is STILL open / awaiting TTFT.
        clock.advance(ms: 250)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_b2_add")
        let fullFinal = "查一下明天东京的天气，然后总结发给我自己"
        session.dispatchEventForTesting(.userTranscript(fullFinal, isFinal: true), telemetryUtteranceID: "u_b2_add")
        try? await Task.sleep(nanoseconds: 60_000_000)

        let h1TerminatedDuringSpeech = await h1.isTerminated
        XCTAssertFalse(h1TerminatedDuringSpeech, "Branch 2 must NOT brutally cancel an in-progress good first step")
        let countBeforeStep1Done = await responsesRecorder.requestCount()
        XCTAssertEqual(countBeforeStep1Done, 1, "Continuation must wait for step 1 rather than aborting it mid-flight")

        // Now Step 1 completes (`stop`) -> queued additive Final hands off seamlessly on `previous_response_id = "resp_early_b2"`!
        await h1.yieldSSE(sseCompletedPayload(
            responseID: "resp_early_b2",
            deltas: ["ink text1 white 24 220,220:Checking Tokyo weather\nstop\n"]
        ))
        await h1.finish()

        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent, "Branch 2 queued Final must automatically execute once Step 1 finishes")
        let req2Obj = try await responsesRecorder.decodedBody(at: 1)
        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertEqual(req2Obj["previous_response_id"] as? String, "resp_early_b2")
        XCTAssertTrue(req2Text.contains("[User finished speaking; earlier partial \"\(partial)\" already started"))
        XCTAssertTrue(req2Text.contains(fullFinal))

        // Complete req2 cleanly before Part B.
        let rawH2 = await responsesRecorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_b2_done", deltas: ["stop\n"]))
        await h2.finish()
        _ = await waitUntil { !session.hasActiveEarlyPlannerTurnForTesting && state.phase == .listening }

        // Part B: Exact identical Final (outer whitespace only) -> MUST NOT dispatch a duplicate turn!
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_b2_same")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天上海天气", isFinal: false), telemetryUtteranceID: "u_b2_same")
        let req3Sent = await waitUntil { await responsesRecorder.requestCount() == 3 }
        XCTAssertTrue(req3Sent)
        let rawH3 = await responsesRecorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_b2_same")
        session.dispatchEventForTesting(.userTranscript("  查一下明天上海天气  ", isFinal: true), telemetryUtteranceID: "u_b2_same")
        await h3.yieldSSE(sseCompletedPayload(responseID: "resp_b2_same", deltas: ["stop\n"]))
        await h3.finish()
        try? await Task.sleep(nanoseconds: 100_000_000)
        let finalCount = await responsesRecorder.requestCount()
        XCTAssertEqual(finalCount, 3, "Identical Final must NOT trigger a duplicate turn")
    }

    // MARK: - 10. Branch 3: Contradiction / Brake Immediately Cancels In-Flight Early Turn

    @MainActor
    func testBranch3ContradictionAndBrakeCancelInFlightEarlyTurnImmediately() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 600.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // Part A: Target contradiction (`lexical_rewrite`: Safari -> Chrome) cancels stream 1 & replans!
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_b3_rewrite")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("打开 Safari 搜一下明天的天气", isFinal: false), telemetryUtteranceID: "u_b3_rewrite")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_b3_rewrite")
        session.dispatchEventForTesting(.userTranscript("打开 Chrome 搜一下明天的天气", isFinal: true), telemetryUtteranceID: "u_b3_rewrite")

        let h1Cancelled = await waitUntil { await h1.isTerminated }
        XCTAssertTrue(h1Cancelled, "Branch 3 contradiction must immediately cancel in-flight early stream")
        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent, "Branch 3 contradiction must immediately replan from full Final")
        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertTrue(req2Text.contains("打开 Chrome 搜一下明天的天气"))
        XCTAssertFalse(req2Text.contains("[User finished speaking; earlier partial"), "Replan must not claim cancelled partial already succeeded")

        // Complete req2 cleanly before Part B.
        let rawH2 = await responsesRecorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_b3_replan", deltas: ["stop\n"]))
        await h2.finish()
        _ = await waitUntil { state.phase == .listening }

        // Part B: Pure cancel / brake Final ("算了") cancels in-flight early stream and sends ZERO replan!
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_b3_cancel")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天东京天气，然后", isFinal: false), telemetryUtteranceID: "u_b3_cancel")
        let req3Sent = await waitUntil { await responsesRecorder.requestCount() == 3 }
        XCTAssertTrue(req3Sent)
        let rawH3 = await responsesRecorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_b3_cancel")
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: true), telemetryUtteranceID: "u_b3_cancel")

        let h3Cancelled = await waitUntil { await h3.isTerminated }
        XCTAssertTrue(h3Cancelled, "Pure cancel Final must immediately cancel in-flight early stream")
        try? await Task.sleep(nanoseconds: 80_000_000)
        let finalCount = await responsesRecorder.requestCount()
        XCTAssertEqual(finalCount, 3, "Pure cancel must stop cleanly without sending a replan request")
        XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
    }

    // MARK: - 11. Round-1 Playbook B P1 Negative Controls (Fixes 1–7)

    @MainActor
    func testP1_1RevisedPartialSearchAliceToBobDiscardsStaleVerdictAndEvaluatesBob() async throws {
        // Round-2 #1: Word/token-boundary prefix checks must reject mid-word, mid-number, and token-joining extensions.
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Search Ann", currentText: "Search Anna"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Type 1", currentText: "Type 10"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Type 1", currentText: "Type 1.5"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Open a", currentText: "Open a.com"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "file", currentText: "file_2"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "1", currentText: "1,000"))
        XCTAssertFalse(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Set 10", currentText: "Set 10%"))
        XCTAssertTrue(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Search Ann", currentText: "Search Ann and reply"))
        XCTAssertTrue(CloudDecisionSidecarClient.isConsistentPrefix(evaluatedText: "Type 1", currentText: "Type 1, then save"))
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Search Ann", fullFinal: "Search Anna") {
            // Expected
        } else {
            XCTFail("'Search Ann' -> 'Search Anna' must not classify as additive")
        }
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Type 1", fullFinal: "Type 10") {
            // Expected
        } else {
            XCTFail("'Type 1' -> 'Type 10' must not classify as additive")
        }
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Type 1", fullFinal: "Type 1.5") {
            // Expected
        } else {
            XCTFail("'Type 1' -> 'Type 1.5' must not classify as additive")
        }
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Open a", fullFinal: "Open a.com") {
            // Expected
        } else {
            XCTFail("'Open a' -> 'Open a.com' must not classify as additive")
        }

        // Round-2 #2: Even when Alice completes in 100ms (<400ms cadence) while Bob is pending,
        // Bob is NOT dropped — the sidecar schedules a delayed retry for the remaining cadence window and dispatches Bob!
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if raw.contains("Search Alice") {
                return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 100)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 10)
        }
        let liveClockOffset: TimeInterval = 0
        let responsesRecorder = DecisionResponsesRecorder()
        let realNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime + liveClockOffset }
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.openai.azure.com/",
            "AZURE_OPENAI_API_KEY": "test-responses-key",
            "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "0",
            "SKYDIVE_KV_WARMUP": "0",
            "SKYDIVE_TELEMETRY": "0",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_DECISION_CADENCE_MS": "220",
            "SKYDIVE_DECISION_API_KEY": "test-decision-key",
        ])
        let frame = try makeSolidFrame()
        let responsesClient = ResponsesClient(
            config: cfg,
            model: "gpt-6.1-terra",
            sessionID: "decision-p1-1-r2",
            telemetry: TelemetryLogger(enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-responses-key"] },
            streamExecutorOverride: { req in
                let handle = DecisionControlledSSEHandle()
                var capturedCont: AsyncThrowingStream<Data, Error>.Continuation!
                let stream = AsyncThrowingStream<Data, Error> { cont in capturedCont = cont }
                capturedCont.onTermination = { _ in Task { await handle.markTerminated() } }
                await handle.attach(capturedCont)
                await responsesRecorder.record(request: req, handle: handle)
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let sidecar = CloudDecisionSidecarClient(
            config: cfg,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: realNow
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: responsesClient,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 801) },
                postActionSleep: { _ in }
            ),
            cloudDecisionSidecar: sidecar
        )
        let syntheticStartOffset = realNow() - 1.35
        var usePastStart = true
        session.monotonicNowProvider = { usePastStart ? syntheticStartOffset : realNow() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p1_rev")
        usePastStart = false
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "u_p1_rev")

        // Wait until Alice is in flight, then revise to Bob ONLY ~30ms later (Alice finishes at 100ms < 220ms cadence!).
        let aliceSent = await waitUntil { MockDecisionHTTPProtocol.postRequests.count == 1 }
        XCTAssertTrue(aliceSent)
        try? await Task.sleep(nanoseconds: 30_000_000)
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: false), telemetryUtteranceID: "u_p1_rev")

        // Alice completes at ~100ms (< 220ms cadence), discards stale verdict, preserves Bob, and retries after remaining ~120ms!
        let dispatched = await waitUntil(timeoutSeconds: 1.5) { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(dispatched, "Revised partial 'Search Bob' must NOT be dropped when Alice finishes before cadence window")
        let reqText = try await responsesRecorder.userMessageText(at: 0)
        XCTAssertTrue(reqText.contains("Search Bob"), "Early turn must dispatch revised 'Search Bob', got: \(reqText)")
        XCTAssertFalse(reqText.contains("Search Alice"), "Stale 'Search Alice' verdict must NEVER be dispatched")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2, "Both Alice (discarded) and Bob (retried after cadence) should be scored")
    }

    @MainActor
    func testP1_2IdleBrakeInvalidatesInFlightCloudDecision() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            // Delay positive verdict so idle "算了" brake arrives while cloud Decision is still in flight.
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 140)
        }
        let clock = DecisionFakeClock(start: 800.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p1_brake")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天东京天气，然后", isFinal: false), telemetryUtteranceID: "u_p1_brake")

        let cloudInFlight = await waitUntil { MockDecisionHTTPProtocol.postRequests.count == 1 }
        XCTAssertTrue(cloudInFlight)

        // Idle partial triggers brake BEFORE the in-flight cloud response returns.
        clock.advance(ms: 50)
        session.dispatchEventForTesting(.userTranscript("算了", isFinal: false), telemetryUtteranceID: "u_p1_brake")
        XCTAssertEqual(session.speechChainTracker.activeChain?.braked, true)

        // Wait well past the 140ms delayed cloud response -> ZERO early planner turns may dispatch!
        try? await Task.sleep(nanoseconds: 240_000_000)
        let dispatchedCount = await responsesRecorder.requestCount()
        XCTAssertEqual(dispatchedCount, 0, "Idle brake must invalidate in-flight cloud Decision and NEVER dispatch cancelled plan")
        XCTAssertFalse(session.hasActiveEarlyPlannerTurnForTesting)
    }

    @MainActor
    func testP1_3AnonymousAndUntrackedUIDNeverHijackActiveChain() async throws {
        // Unit verification on SpeechChainTracker directly.
        var tracker = SpeechChainTracker()
        let (chain, _) = tracker.onSpeechStarted(utteranceID: "u_real_1", at: 100.0, hasUnactedPrior: false)
        XCTAssertTrue(tracker.matchesChain(utteranceID: "u_real_1", chainID: chain.chainID))
        XCTAssertFalse(tracker.matchesChain(utteranceID: nil, chainID: chain.chainID), "Anonymous nil UID must NEVER match active chain")
        XCTAssertFalse(tracker.matchesChain(utteranceID: "", chainID: chain.chainID), "Empty UID must NEVER match active chain")
        XCTAssertFalse(tracker.matchesChain(utteranceID: "u_stranger", chainID: chain.chainID), "Untracked UID must NEVER match active chain")

        // Unknown / nil UIDs must not attach or mutate active chain via stop / deferred / partial.
        tracker.onSpeechStopped(utteranceID: nil, at: 100.5)
        tracker.onSpeechStopped(utteranceID: "u_stranger", at: 100.6)
        XCTAssertNil(tracker.activeChain?.lastSegmentEndedAtMonotonic, "Untracked/anonymous stop must not mutate chain stop time")
        XCTAssertNil(tracker.recordDeferredFinal("unrelated", utteranceID: nil, at: 100.7))
        XCTAssertNil(tracker.recordDeferredFinal("unrelated", utteranceID: "u_stranger", at: 100.7))
        XCTAssertNil(tracker.updateLivePartial("unrelated", utteranceID: nil, at: 100.8))
        XCTAssertNil(tracker.updateLivePartial("unrelated", utteranceID: "u_stranger", at: 100.8))
        XCTAssertEqual(tracker.activeChain?.utteranceIDs, ["u_real_1"])
        XCTAssertEqual(tracker.activeChain?.livePartialText, "")

        // Integration verification: late anonymous Final (`telemetryUtteranceID: nil`) must NEVER hijack an active early turn!
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 900.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_chain_owner")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天东京天气，然后", isFinal: false), telemetryUtteranceID: "u_chain_owner")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        // Complete the early turn so it awaits `u_chain_owner`'s real Final.
        await h1.yieldSSE(sseCompletedPayload(responseID: "resp_owner_early", deltas: ["stop\n"]))
        await h1.finish()
        let earlyWaiting = await waitUntil { session.hasActiveEarlyPlannerTurnForTesting && !session.isEarlyPlannerTurnRunningForTesting }
        XCTAssertTrue(earlyWaiting)

        // An unrelated anonymous Final (`telemetryUtteranceID: nil`) arrives -> must NOT match `u_chain_owner`'s early chain!
        let ownerChainID = try XCTUnwrap(session.speechChainTracker.activeChain?.chainID)
        XCTAssertFalse(session.speechChainTracker.matchesChain(utteranceID: nil, chainID: ownerChainID))
        XCTAssertFalse(session.speechChainTracker.matchesChain(utteranceID: "u_late_other", chainID: ownerChainID))
    }

    @MainActor
    func testP1_4StrictIdenticalFinalNeverSwallowsCaseOrInternalPunctuationRevisions() async throws {
        // Pure classifier checks:
        XCTAssertEqual(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "Type ABC", fullFinal: "  Type ABC  "),
            .identical,
            "Exact match after trimming outer whitespace must be .identical"
        )
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Type ABC", fullFinal: "Type abc") {
            // Expected: case revision is NEVER swallowed as identical!
        } else {
            XCTFail("Case-only revision 'Type ABC' -> 'Type abc' must NOT be treated as .identical")
        }
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Send 1.5", fullFinal: "Send 1,5") {
            // Expected: internal punctuation revision is NEVER swallowed as identical!
        } else {
            XCTFail("Internal punctuation revision 'Send 1.5' -> 'Send 1,5' must NOT be treated as .identical")
        }
        if case .contradictionOrCancel = EarlyTurnFinalClassification.classify(dispatchedPartial: "Type ABC", fullFinal: "Type abc and save") {
            // Expected: case revision inside prefix must NOT silently slip through as additive!
        } else {
            XCTFail("Case revision inside prefix 'Type ABC' -> 'Type abc and save' must NOT be treated as additive")
        }

        // End-to-end DesktopSession check: "Type ABC" -> "Type abc" cancels & replans (NOT swallowed!).
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 1000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p1_case")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Type ABC", isFinal: false), telemetryUtteranceID: "u_p1_case")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p1_case")
        session.dispatchEventForTesting(.userTranscript("Type abc", isFinal: true), telemetryUtteranceID: "u_p1_case")

        let h1Cancelled = await waitUntil { await h1.isTerminated }
        XCTAssertTrue(h1Cancelled, "Case revision Final must cancel in-flight early turn instead of swallowing")
        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent, "Case revision Final must dispatch replan with 'Type abc'")
        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertTrue(req2Text.contains("Type abc"))
    }

    @MainActor
    func testP1_5EarlyPlannerDispatchedBlocksDuplicateDecisionAndSpeculativeOnSameChain() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 1100.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // 1. Leading partial triggers Decision early planner dispatch.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_p1_mutex")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天天气，然后", isFinal: false), telemetryUtteranceID: "u_p1_mutex")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        XCTAssertEqual(session.speechChainTracker.activeChain?.earlyPlannerDispatched, true)

        // 2. Early turn completes cleanly while user is STILL speaking on the SAME chain (`hasActiveTurn` -> false).
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)
        await h1.yieldSSE(sseCompletedPayload(responseID: "resp_mutex_early", deltas: ["stop\n"]))
        await h1.finish()
        let earlyFinished = await waitUntil { !session.isEarlyPlannerTurnRunningForTesting && session.hasActiveEarlyPlannerTurnForTesting }
        XCTAssertTrue(earlyFinished)

        // 3. Subsequent partials AND speechStopped on the SAME chain MUST NOT trigger a second Decision
        // call OR a Speculative Partial ASR launch (strict atomic mutual exclusion per chain).
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("查一下明天天气，然后发消息给张三", isFinal: false), telemetryUtteranceID: "u_p1_mutex")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_p1_mutex")
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1, "No second Decision call on same chain")
        XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting, "Speculative Partial ASR must NEVER launch after earlyPlannerDispatched")
        let countAfterStop = await responsesRecorder.requestCount()
        XCTAssertEqual(countAfterStop, 1, "Zero double dispatch before Final arrives")
    }

    func testP1_6ImplicitEndpointDerivationRejectsNonAzureAndInsecureHTTPEndpoints() async {
        // Plain HTTP implicit endpoints MUST be rejected (`nil`).
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "http://chaoqun-skydive-jpe.openai.azure.com/",
        ])))
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "SKYDIVE_RESPONSES_ENDPOINT": "http://chaoqun-skydive-jpe.services.ai.azure.com/openai/v1/responses",
        ])))

        // Arbitrary non-Azure HTTPS hosts MUST be rejected on implicit derivation (`nil`).
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://evil.example.com/",
        ])))
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "SKYDIVE_RESPONSES_ENDPOINT": "https://api.openai.com/v1/responses",
        ])))
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://.openai.azure.com/",
        ])))

        // Explicit `SKYDIVE_DECISION_ENDPOINT` with plain `http://` MUST also be rejected (`nil`).
        XCTAssertNil(CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
            "SKYDIVE_DECISION_ENDPOINT": "http://chaoqun-skydive-jpe.services.ai.azure.com",
        ])))

        // Valid HTTPS recognized Azure AI host `.services.ai.azure.com` passes cleanly.
        XCTAssertEqual(
            CloudDecisionSidecarClient.resolveEndpointURL(config: EnvConfig(values: [
                "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com/",
            ]))?.absoluteString,
            "https://chaoqun-skydive-jpe.services.ai.azure.com/providers/microsoft/v1/systemone"
        )

        // Rejected endpoint abstains cleanly with 0 network calls!
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let insecureClient = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "AZURE_OPENAI_ENDPOINT": "https://evil.example.com/",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_API_KEY": "secret",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        let res = await insecureClient.evaluate(snapshot: .init(
            speechChainID: "c_insecure",
            combinedText: "查一下明天天气然后发给我",
            chainStartedAtMonotonic: 10.0,
            timestampMonotonic: 12.0,
            frontmostApp: "Finder"
        ))
        XCTAssertEqual(res?.outcome, .abstain)
        XCTAssertEqual(res?.abstainReason, "missing_or_insecure_endpoint")
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 0, "Insecure/non-Azure endpoint must make 0 HTTP calls")
    }

    func testP1_7TruePhysicalSingleFlightDuringShieldedTimeoutAndWallClockCadence() async throws {
        // Part A: Request submitted AFTER 50ms logical timeout while Request 1 (240ms) is STILL physically in flight
        // must NOT overlap Request 1 (peak concurrency strictly == 1)!
        let clock = DecisionFakeClock(start: 1200.0)
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if !raw.contains("发给我自己") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 240)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 10)
        }
        let client = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_TIMEOUT_MS": "50",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )

        let start = clock.now
        clock.advance(ms: 1300) // t = +1300ms
        let followUps = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        let r1 = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_phys",
                combinedText: "第一段查询内容",
                chainStartedAtMonotonic: start,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onFollowUpResult: { res in followUps.withLock { $0.append(res) } }
        )
        XCTAssertEqual(r1?.outcome, .abstain)
        XCTAssertEqual(r1?.abstainReason, "timeout")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)

        // Advance wall clock by 450ms (>=400ms cadence), while Request 1 (240ms real delay) is STILL physically running!
        clock.advance(ms: 450)
        let rDuringShield = await client.evaluate(snapshot: .init(
            speechChainID: "c_phys",
            combinedText: "第一段查询内容然后发给我自己",
            chainStartedAtMonotonic: start,
            timestampMonotonic: clock.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(rDuringShield, "Tick arriving during shielded physical flight must queue instead of overlapping")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1, "Must NOT launch overlapping HTTP request while Request 1 is still physically in flight")
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 1)

        // Wait for Request 1 (240ms) to finish physically -> queued snapshot drains cleanly afterwards with peakConcurrency == 1!
        let drained = await waitUntil(timeoutSeconds: 1.5) {
            MockDecisionHTTPProtocol.postRequests.count == 2 && followUps.withLock { $0.count == 1 }
        }
        XCTAssertTrue(drained, "Queued snapshot must drain cleanly after shielded physical task completes")
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 1, "Peak physical HTTP concurrency must NEVER exceed 1")
        XCTAssertEqual(followUps.withLock { $0.first?.outcome }, .dispatchEarly)

        // Part B: Wall-clock cadence check — queued snapshot whose older `timestampMonotonic` was only 100ms
        // after Request 1 started STILL fires once actual wall-clock time reaches >= 400ms, AND a request
        // arriving when wall-clock time is only 200ms after `lastRequestStartedAt` is blocked even if
        // `snapshot.timestampMonotonic` claims +500ms!
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 80)
        }
        let clockB = DecisionFakeClock(start: 2000.0)
        let clientB = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clockB.now }
        )
        let startB = clockB.now
        clockB.advance(ms: 1300) // wall clock = 2001.300
        let firstB = await clientB.evaluate(snapshot: .init(
            speechChainID: "c_cadence",
            combinedText: "查一下天气",
            chainStartedAtMonotonic: startB,
            timestampMonotonic: clockB.now,
            frontmostApp: "Finder"
        ))
        XCTAssertEqual(firstB?.outcome, .hold)
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)

        // Wall clock only advanced 200ms (< 400ms), even though snapshot carries a misleading +500ms timestamp -> MUST block!
        clockB.advance(ms: 200)
        let blockedByWallClock = await clientB.evaluate(snapshot: .init(
            speechChainID: "c_cadence",
            combinedText: "查一下天气然后发给我",
            chainStartedAtMonotonic: startB,
            timestampMonotonic: startB + 1.80,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(blockedByWallClock, "Cadence must be enforced against actual wall-clock time since lastRequestStartedAt")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 1)

        // Wall clock advances another 210ms (total 410ms >= 400ms), even with an older queued snapshot timestamp (+1.40s) -> MUST fire!
        clockB.advance(ms: 210)
        let allowedByWallClock = await clientB.evaluate(snapshot: .init(
            speechChainID: "c_cadence",
            combinedText: "查一下天气然后发给我",
            chainStartedAtMonotonic: startB,
            timestampMonotonic: startB + 1.40,
            frontmostApp: "Finder"
        ))
        XCTAssertEqual(allowedByWallClock?.outcome, .hold, "Queued snapshot with older timestamp must fire once actual wall-clock cadence >= 400ms")
        XCTAssertEqual(MockDecisionHTTPProtocol.postRequests.count, 2)

        // Part C (Round-2 #3): `reset()` while a shielded HTTP request is draining MUST preserve
        // `physicalInFlight == true`, monotonically increment `globalResetGeneration`, and reject old-generation verdicts!
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 220)
        }
        let clockC = DecisionFakeClock(start: 3000.0)
        let clientC = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_TIMEOUT_MS": "50",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clockC.now }
        )
        let startC = clockC.now
        clockC.advance(ms: 1300)
        let genBefore = await clientC.globalResetGenerationForTesting
        let timedOutBeforeReset = await clientC.evaluate(snapshot: .init(
            speechChainID: "c_reset_guard",
            combinedText: "查一下明天的日程然后安排会议",
            chainStartedAtMonotonic: startC,
            timestampMonotonic: clockC.now,
            frontmostApp: "Finder"
        ))
        XCTAssertEqual(timedOutBeforeReset?.outcome, .abstain)
        XCTAssertEqual(timedOutBeforeReset?.abstainReason, "timeout")
        let inFlightBeforeReset = await clientC.isPhysicalInFlightForTesting
        XCTAssertTrue(inFlightBeforeReset)

        // Call reset() while the 220ms shielded HTTP task is STILL physically draining!
        await clientC.reset()
        let genAfter = await clientC.globalResetGenerationForTesting
        let inFlightAfterReset = await clientC.isPhysicalInFlightForTesting
        XCTAssertEqual(genAfter, genBefore + 1, "reset() must monotonically increment globalResetGeneration")
        XCTAssertTrue(inFlightAfterReset, "reset() must NOT clear physicalInFlight while shielded request is still draining")

        // A post-reset evaluation while the old request is draining must NOT overlap (peakConcurrency == 1)!
        let postResetQueued = await clientC.evaluate(snapshot: .init(
            speechChainID: "c_post_reset",
            combinedText: "打开设置查看网络状态",
            chainStartedAtMonotonic: startC,
            timestampMonotonic: clockC.now,
            frontmostApp: "Finder"
        ))
        XCTAssertNil(postResetQueued)
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 1)

        // Wait for old shielded task to drain -> clears physicalInFlight cleanly without overlapping!
        let clearedAfterDrain = await waitUntil(timeoutSeconds: 1.5) {
            let inFlight = await clientC.isPhysicalInFlightForTesting
            return MockDecisionHTTPProtocol.postRequests.count == 2 && !inFlight
        }
        XCTAssertTrue(clearedAfterDrain)
        XCTAssertEqual(MockDecisionHTTPProtocol.peakConcurrency, 1)
    }

    @MainActor
    func testStaleRevokedPermitFromInterruptedTurnDoesNotBlockNextIdleEarlyPlannerDispatch() async throws {
        // After an earlier turn ends interrupted (`executionPermit.revoke()`), starting a brand-new idle
        // utterance must cleanly allow Layer-1 Decision early dispatch without `execution_permit_blocked`.
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 4000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // 1. Simulate a prior turn interrupted (`executionPermit.revoke()` leaving a dead `.revoked` permit).
        session.submitTextPrompt("previous turn")
        let priorSent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(priorSent)
        session.interrupt(playCue: false)
        XCTAssertTrue(session.executionPermit.isRevoked, "Interrupt revokes the interrupted turn's permit")

        // 2. Composing still blocks early dispatch while active, and clears cleanly once composing ends.
        clock.advance(ms: 1000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u014")
        XCTAssertFalse(session.executionPermit.isRevoked, "New idle speechStarted must clear stale revoked permit")
        state.isTextComposing = true
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("打开 Teams 给玉玲发一条消息", isFinal: false), telemetryUtteranceID: "u014")
        try? await Task.sleep(nanoseconds: 60_000_000)
        let countWhileComposing = await responsesRecorder.requestCount()
        XCTAssertEqual(countWhileComposing, 1, "Composing must still block early dispatch")
        state.isTextComposing = false

        // 3. Revoke permit again while idle and verify Decision early dispatch succeeds cleanly on a new utterance!
        session.interrupt(playCue: false)
        XCTAssertTrue(session.executionPermit.isRevoked)
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u016_cloud")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("查一下明天东京天气，然后总结一下", isFinal: false), telemetryUtteranceID: "u016_cloud")
        let cloudDispatched = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(cloudDispatched, "Layer-1 Decision early dispatch must not be blocked by stale revoked permit from prior turn")
    }

    // MARK: - 12. Issue #153: Aligned Fragment TTL, Early-Planner Telemetry Stage & UID Lineage, and Ordered Verdicts

    @MainActor
    func testIssue153SpeechChainTrackerAlignedTTLInactivityAndHardCapPruning() async throws {
        // Shared TTL constants must match UnactedVoiceFragmentBuffer exactly.
        XCTAssertEqual(SpeechChainTracker.defaultInactivityTTLSeconds, UnactedVoiceFragmentBuffer.defaultMaxWindowSeconds)
        XCTAssertEqual(SpeechChainTracker.defaultMaxRetentionTTLSeconds, UnactedVoiceFragmentBuffer.defaultMaxTotalRetentionSeconds)
        XCTAssertEqual(SpeechChainTracker.defaultMaxDeferredFragments, UnactedVoiceFragmentBuffer.defaultMaxFragments)

        // 1. Unit positive & negative controls on SpeechChainTracker directly:
        //    - Continuous activity keeps deferred fragment alive past 15s up to 30s hard cap.
        //    - Anonymous/stranger UID partials MUST NOT extend inactivity TTL.
        //    - >15s inactivity evicts deferred fragments and strips their UIDs from utteranceIDs.
        //    - >30s hard cap evicts aged deferred fragments while preserving fresher ones + active UID.
        var tracker = SpeechChainTracker()
        let (c1, _) = tracker.onSpeechStarted(utteranceID: "u_old", at: 100.0, hasUnactedPrior: false)
        tracker.onSpeechStopped(utteranceID: "u_old", at: 101.0)
        _ = tracker.onSpeechStarted(utteranceID: "u_mid", at: 101.5, hasUnactedPrior: true)
        _ = tracker.recordDeferredFinal("旧碎片一", utteranceID: "u_old", at: 101.6)

        // Stranger & anonymous UIDs cannot extend the inactivity anchor.
        _ = tracker.noteSpeechActivity(utteranceID: nil, at: 112.0)
        _ = tracker.noteSpeechActivity(utteranceID: "u_stranger", at: 112.0)
        XCTAssertEqual(tracker.activeChain?.lastDeferredActivityAtMonotonic ?? -1, 101.6, accuracy: 1e-6)

        // Non-mutating projection past 15s inactivity (`117.0 - 101.6 = 15.4s > 15s`) drops `u_old`.
        XCTAssertEqual(tracker.combinedChainText(at: 117.0), "")
        XCTAssertEqual(tracker.utteranceIDs(at: 117.0), ["u_mid"])
        XCTAssertEqual(tracker.composeFinalText(finalSegment: "新句", forChainID: c1.chainID, at: 117.0), "新句")

        // Admitted activity within 15s (`112.0 - 101.6 = 10.4s <= 15s`) retains `u_old` across 15s up to 30s.
        _ = tracker.updateLivePartial("继续说", utteranceID: "u_mid", at: 112.0)
        XCTAssertEqual(tracker.activeChain?.deferredFragments, ["旧碎片一"])
        _ = tracker.updateLivePartial("继续说话中", utteranceID: "u_mid", at: 122.0)
        XCTAssertEqual(tracker.activeChain?.deferredFragments, ["旧碎片一"])
        tracker.onSpeechStopped(utteranceID: "u_mid", at: 122.5)
        _ = tracker.onSpeechStarted(utteranceID: "u_cur", at: 123.0, hasUnactedPrior: true)
        _ = tracker.recordDeferredFinal("新碎片二", utteranceID: "u_mid", at: 123.1)
        XCTAssertEqual(tracker.activeChain?.deferredFragments, ["旧碎片一", "新碎片二"])
        XCTAssertEqual(tracker.activeChain?.utteranceIDs, ["u_old", "u_mid", "u_cur"])

        // At t=132.0: `u_old` age is 30.4s (> 30s hard cap), `u_mid` age is 8.9s (<= 30s), idle gap < 15s.
        // Only `u_old` is evicted from deferredFragments, combinedChainText, composeFinalText, and utteranceIDs!
        let updated = try XCTUnwrap(tracker.updateLivePartial("查一下天气", utteranceID: "u_cur", at: 132.0))
        XCTAssertEqual(updated.deferredFragments, ["新碎片二"])
        XCTAssertEqual(updated.utteranceIDs, ["u_mid", "u_cur"])
        XCTAssertFalse(updated.combinedChainText.contains("旧碎片一"))
        XCTAssertTrue(updated.combinedChainText.contains("新碎片二"))
        XCTAssertTrue(updated.combinedChainText.contains("查一下天气"))
        let composed = tracker.composeFinalText(finalSegment: "查一下天气", forChainID: c1.chainID)
        XCTAssertFalse(composed.contains("旧碎片一"))
        XCTAssertTrue(composed.contains("新碎片二"))

        // Now >15s silence (`148.0 - 132.0 = 16.0s > 15s`) evicts `u_mid` as well, leaving only `u_cur`.
        let afterIdle = try XCTUnwrap(tracker.updateLivePartial("只要最新这句", utteranceID: "u_cur", at: 148.0))
        XCTAssertTrue(afterIdle.deferredFragments.isEmpty)
        XCTAssertEqual(afterIdle.utteranceIDs, ["u_cur"])
        XCTAssertEqual(afterIdle.combinedChainText, "只要最新这句")

        // 2. End-to-end DesktopSession verification: >30s expired deferred fragment is NEVER sent to
        //    CloudDecisionSidecarClient, while fresher deferred fragments remain synchronized with unactedVoiceBuffer.
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.holdResponseJSON)
        }
        let clock = DecisionFakeClock(start: 5000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: [
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
            ],
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // u041 deferred at t=+1.0s
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u041")
        clock.advance(ms: 500)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u041")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u042")
        clock.advance(ms: 100) // t=+1.0s
        session.dispatchEventForTesting(.userTranscript("过期旧指令Alpha", isFinal: true), telemetryUtteranceID: "u041")

        // Keep chain active across 15s into u042 -> u043 (`u042` deferred at t=+15.0s)
        clock.advance(ms: 10_000) // t=+11.0s (idle 10s <= 15s)
        session.dispatchEventForTesting(.userTranscript("中间铺垫Beta", isFinal: false), telemetryUtteranceID: "u042")
        let firstPosted = await waitUntil { MockDecisionHTTPProtocol.postRequests.count == 1 }
        XCTAssertTrue(firstPosted)
        let firstBody = String(decoding: try XCTUnwrap(MockDecisionHTTPProtocol.postRequests.first).bodyData, as: UTF8.self)
        XCTAssertTrue(firstBody.contains("过期旧指令Alpha"), "Within TTL, deferred fragment must still be included")

        clock.advance(ms: 3_500) // t=+14.5s
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u042")
        clock.advance(ms: 400) // t=+14.9s
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u043")
        clock.advance(ms: 100) // t=+15.0s
        session.dispatchEventForTesting(.userTranscript("中间铺垫Beta", isFinal: true), telemetryUtteranceID: "u042")

        // Admitted partial at t=+25.0s keeps u042 alive (age 10s) and u041 still <=30s (age 24s).
        clock.advance(ms: 10_000) // t=+25.0s
        session.dispatchEventForTesting(.userTranscript("准备查询天气", isFinal: false), telemetryUtteranceID: "u043")
        let preExpiryPosted = await waitUntil { MockDecisionHTTPProtocol.postRequests.count == 2 }
        XCTAssertTrue(preExpiryPosted)
        let preExpiryBody = String(decoding: try XCTUnwrap(MockDecisionHTTPProtocol.postRequests.last).bodyData, as: UTF8.self)
        XCTAssertTrue(preExpiryBody.contains("过期旧指令Alpha"), "At 24s continuous monologue (<= 30s hard cap), u041 is still retained")

        // Advance to t=+32.0s: u041 age = 31.0s (> 30s hard cap!), u042 age = 17.0s (<= 30s), idle = 7.0s (<= 15s).
        let postCountBeforeExpiry = MockDecisionHTTPProtocol.postRequests.count
        clock.advance(ms: 7_000) // t=+32.0s
        session.dispatchEventForTesting(.userTranscript("准备查询明天北京天气", isFinal: false), telemetryUtteranceID: "u043")
        let postExpiryPosted = await waitUntil { MockDecisionHTTPProtocol.postRequests.count > postCountBeforeExpiry }
        XCTAssertTrue(postExpiryPosted)

        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u042"])
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, ["中间铺垫Beta"])
        XCTAssertEqual(session.speechChainTracker.activeChain?.utteranceIDs, ["u042", "u043"])

        let postExpiryReq = try XCTUnwrap(MockDecisionHTTPProtocol.postRequests.last)
        let postExpiryBody = String(decoding: postExpiryReq.bodyData, as: UTF8.self)
        XCTAssertFalse(
            postExpiryBody.contains("过期旧指令Alpha"),
            "Cloud Decision must NEVER receive >30s expired deferred fragments"
        )
        XCTAssertTrue(postExpiryBody.contains("中间铺垫Beta"))
        XCTAssertTrue(postExpiryBody.contains("准备查询明天北京天气"))

        // Advance >15s without speech activity (t=+48.0s): u042 also expires by inactivity TTL!
        let postCountBeforeIdle = MockDecisionHTTPProtocol.postRequests.count
        clock.advance(ms: 16_000) // t=+48.0s (idle 16s > 15s)
        session.dispatchEventForTesting(.userTranscript("只看上海明天天气预报", isFinal: false), telemetryUtteranceID: "u043")
        let postIdlePosted = await waitUntil { MockDecisionHTTPProtocol.postRequests.count > postCountBeforeIdle }
        XCTAssertTrue(postIdlePosted)

        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, [])
        XCTAssertEqual(session.speechChainTracker.activeChain?.utteranceIDs, ["u043"])
        let postIdleReq = try XCTUnwrap(MockDecisionHTTPProtocol.postRequests.last)
        let postIdleBody = String(decoding: postIdleReq.bodyData, as: UTF8.self)
        XCTAssertFalse(postIdleBody.contains("过期旧指令Alpha"))
        XCTAssertFalse(postIdleBody.contains("中间铺垫Beta"))
        XCTAssertTrue(postIdleBody.contains("只看上海明天天气预报"))
    }

    @MainActor
    func testIssue153EarlyPlannerTelemetryStageAndCrossBranchUIDLineage() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 6000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // --- Part A: Branch 3 (`branch3_cancel_replan` via `lexical_rewrite`) across 3-segment chain u057 -> u061 -> u062 ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u057")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u057")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u061")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("帮我", isFinal: true), telemetryUtteranceID: "u057")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u061")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u062")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("打开", isFinal: true), telemetryUtteranceID: "u061")

        // Elapsed = 1500ms >= 1200ms -> Early-Planner dispatches Turn 1 on partial!
        session.dispatchEventForTesting(.userTranscript("Safari 搜一下明天的天气", isFinal: false), telemetryUtteranceID: "u062")
        let t1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(t1Sent)

        // Lexical rewrite in Final (`Safari` -> `Chrome`) -> Branch 3 cancel + replan (Turn 2)!
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u062")
        session.dispatchEventForTesting(.userTranscript("Chrome 搜一下明天的天气", isFinal: true), telemetryUtteranceID: "u062")
        let t2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(t2Sent)

        // Replan prompt must carry full rewritten chain text without resurrecting cancelled early partial.
        let t2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertTrue(t2Text.contains("Chrome 搜一下明天的天气"))
        XCTAssertFalse(t2Text.contains("[Earlier unexecuted voice]"))
        XCTAssertFalse(t2Text.contains("Safari"))

        let rawH2 = await responsesRecorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_b3_lineage", deltas: ["stop\n"]))
        await h2.finish()
        let b3Done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(b3Done)

        // --- Part B: Branch 1 (`branch1_completed_continue`) across u071 -> u072 ---
        clock.advance(ms: 2500)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u071")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u071")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u072")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("查一下", isFinal: true), telemetryUtteranceID: "u071")
        clock.advance(ms: 600) // total elapsed = 1400ms >= 1200ms
        session.dispatchEventForTesting(.userTranscript("明天东京的天气，然后", isFinal: false), telemetryUtteranceID: "u072")
        let t3Sent = await waitUntil { await responsesRecorder.requestCount() == 3 }
        XCTAssertTrue(t3Sent)

        let rawH3 = await responsesRecorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)
        await h3.yieldSSE(sseCompletedPayload(responseID: "resp_b1_early", deltas: ["stop\n"]))
        await h3.finish()
        let b1EarlyDone = await waitUntil { !session.isEarlyPlannerTurnRunningForTesting && session.hasActiveEarlyPlannerTurnForTesting }
        XCTAssertTrue(b1EarlyDone)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u072")
        session.dispatchEventForTesting(.userTranscript("明天东京的天气，然后发给我自己", isFinal: true), telemetryUtteranceID: "u072")
        let t4Sent = await waitUntil { await responsesRecorder.requestCount() == 4 }
        XCTAssertTrue(t4Sent)

        let rawH4 = await responsesRecorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(sseCompletedPayload(responseID: "resp_b1_cont", deltas: ["stop\n"]))
        await h4.finish()
        let b1Done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(b1Done)

        // --- Part C: Branch 2 (`branch2_queued_continuation`) across u081 -> u082 -> u083 ---
        clock.advance(ms: 2500)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u081")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u081")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u082")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("打开备忘录", isFinal: true), telemetryUtteranceID: "u081")
        clock.advance(ms: 600)
        session.dispatchEventForTesting(.userTranscript("新建一条笔记，然后", isFinal: false), telemetryUtteranceID: "u082")
        let t5Sent = await waitUntil { await responsesRecorder.requestCount() == 5 }
        XCTAssertTrue(t5Sent)
        let rawH5 = await responsesRecorder.handle(at: 4)
        let h5 = try XCTUnwrap(rawH5)

        // While Turn 5 is still running, u082 stops and u083 continues the chain within <= 1200ms!
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u082")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u083")
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u083")
        session.dispatchEventForTesting(.userTranscript("新建一条笔记，然后写上明天开会", isFinal: true), telemetryUtteranceID: "u083")

        // Complete Step 1 -> queued Branch 2 continuation fires seamlessly!
        await h5.yieldSSE(sseCompletedPayload(responseID: "resp_b2_early", deltas: ["stop\n"]))
        await h5.finish()
        let t5ContSent = await waitUntil { await responsesRecorder.requestCount() == 6 }
        XCTAssertTrue(t5ContSent)
        let rawH6 = await responsesRecorder.handle(at: 5)
        let h6 = try XCTUnwrap(rawH6)
        await h6.yieldSSE(sseCompletedPayload(responseID: "resp_b2_cont", deltas: ["stop\n"]))
        await h6.finish()
        let b2Done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(b2Done)

        // --- Part D: Negative control — ordinary non-early Final voice turn keeps `is_final: true, input_stage: "final"` ---
        clock.advance(ms: 2500)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u090_plain")
        clock.advance(ms: 300) // < 1200ms -> no early planner dispatch
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u090_plain")
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true), telemetryUtteranceID: "u090_plain")
        let t6Sent = await waitUntil { await responsesRecorder.requestCount() == 7 }
        XCTAssertTrue(t6Sent)
        let rawH7 = await responsesRecorder.handle(at: 6)
        let h7 = try XCTUnwrap(rawH7)
        await h7.yieldSSE(sseCompletedPayload(responseID: "resp_plain", deltas: ["stop\n"]))
        await h7.finish()
        let plainDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(plainDone)

        // --- Verify Telemetry Events in events.jsonl ---
        session.telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let turnStarts = records.filter { ($0["name"] as? String) == "turn.start" }
        let userInputs = records.filter { ($0["name"] as? String) == "user.input" }
        let handoffs = records.filter { ($0["name"] as? String) == "voice.early_turn_final_handoff" }
        let continuations = records.filter {
            ($0["event_type"] as? String) == "continuation.input"
                && ($0["trigger"] as? String) == "early_turn_final_continuation"
        }

        XCTAssertEqual(turnStarts.count, 6, "Expected 6 turns: B3(early+replan), B1(early+cont), B2(early), Plain(final)")
        XCTAssertEqual(userInputs.count, 6)

        // Turn 1 (B3 early): is_final=false, input_stage=early_partial, full lineage u057->u061->u062
        XCTAssertEqual(turnStarts[0]["utterance_ids"] as? [String], ["u057", "u061", "u062"])
        XCTAssertEqual(userInputs[0]["is_final"] as? Bool, false)
        XCTAssertEqual(userInputs[0]["input_stage"] as? String, "early_partial")

        // Turn 2 (B3 replan): is_final=true, input_stage=final, preserves leading u057->u061->u062!
        XCTAssertEqual(turnStarts[1]["utterance_ids"] as? [String], ["u057", "u061", "u062"])
        XCTAssertEqual(userInputs[1]["is_final"] as? Bool, true)
        XCTAssertEqual(userInputs[1]["input_stage"] as? String, "final")

        // Turn 3 (B1 early) & Turn 4 (B1 continuation): preserves u071->u072 and exact stages!
        XCTAssertEqual(turnStarts[2]["utterance_ids"] as? [String], ["u071", "u072"])
        XCTAssertEqual(userInputs[2]["is_final"] as? Bool, false)
        XCTAssertEqual(userInputs[2]["input_stage"] as? String, "early_partial")
        XCTAssertEqual(turnStarts[3]["utterance_ids"] as? [String], ["u071", "u072"])
        XCTAssertEqual(userInputs[3]["is_final"] as? Bool, true)
        XCTAssertEqual(userInputs[3]["input_stage"] as? String, "final")

        // Turn 5 (B2 early): is_final=false, input_stage=early_partial, continuation carries full u081->u082->u083!
        XCTAssertEqual(turnStarts[4]["utterance_ids"] as? [String], ["u081", "u082"])
        XCTAssertEqual(userInputs[4]["is_final"] as? Bool, false)
        XCTAssertEqual(userInputs[4]["input_stage"] as? String, "early_partial")
        XCTAssertEqual(continuations.count, 1)
        XCTAssertEqual(continuations[0]["utterance_ids"] as? [String], ["u081", "u082", "u083"])

        // Turn 6 (Normal Final negative control): is_final=true, input_stage=final
        XCTAssertEqual(turnStarts[5]["utterance_ids"] as? [String], ["u090_plain"])
        XCTAssertEqual(userInputs[5]["is_final"] as? Bool, true)
        XCTAssertEqual(userInputs[5]["input_stage"] as? String, "final")

        // Handoff telemetry records also carry complete ordered utterance_ids for all 3 branches.
        let b3Handoff = try XCTUnwrap(handoffs.first { ($0["branch"] as? String) == "branch3_cancel_replan" })
        XCTAssertEqual(b3Handoff["utterance_ids"] as? [String], ["u057", "u061", "u062"])
        let b1Handoff = try XCTUnwrap(handoffs.first { ($0["branch"] as? String) == "branch1_completed_continue" })
        XCTAssertEqual(b1Handoff["utterance_ids"] as? [String], ["u071", "u072"])
        let b2Queued = try XCTUnwrap(handoffs.first { ($0["branch"] as? String) == "branch2_queued_continuation" })
        XCTAssertEqual(b2Queued["utterance_ids"] as? [String], ["u081", "u082", "u083"])
        let b2Post = try XCTUnwrap(handoffs.first { ($0["branch"] as? String) == "branch2_post_completion_continue" })
        XCTAssertEqual(b2Post["utterance_ids"] as? [String], ["u081", "u082", "u083"])
    }

    @MainActor
    func testIssue153CloudDecisionVerdictsAndTelemetryEmitInStrictEvaluationOrder() async throws {
        // 1. Direct CloudDecisionSidecarClient unit test: primary + queued multi-hop follow-ups emit
        //    in strict monotonic evaluationSequence & elapsedMs order via `onResult` (zero inversions).
        let clock = DecisionFakeClock(start: 7000.0)
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if raw.contains("第一段") && !raw.contains("第二段") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 90)
            }
            if raw.contains("第二段") && !raw.contains("第三段") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 70)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 10)
        }
        let client = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )

        let chainStart = clock.now
        let delivered = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        clock.advance(ms: 1200)
        async let evalTask = client.evaluate(
            snapshot: .init(
                speechChainID: "c_order_unit",
                combinedText: "第一段查询",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in delivered.withLock { $0.append(res) } }
        )

        // Queue Tick #2 while Tick #1 (90ms delay) is physically in flight.
        try? await Task.sleep(nanoseconds: 25_000_000)
        clock.advance(ms: 450) // +1650ms
        let queued2 = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_order_unit",
                combinedText: "第一段查询然后第二段",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in delivered.withLock { $0.append(res) } }
        )
        XCTAssertNil(queued2)

        // Wait until Tick #2 starts, then queue Tick #3 while Tick #2 (70ms delay) is physically in flight.
        let tick2Started = await waitUntil(timeoutSeconds: 1.5) { MockDecisionHTTPProtocol.postRequests.count == 2 }
        XCTAssertTrue(tick2Started)
        clock.advance(ms: 450) // +2100ms
        let queued3 = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_order_unit",
                combinedText: "第一段查询然后第二段再加第三段",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in delivered.withLock { $0.append(res) } }
        )
        XCTAssertNil(queued3)

        let returnedFirst = await evalTask
        XCTAssertEqual(returnedFirst?.evaluatedText, "第一段查询")
        let ordered = delivered.withLock { $0 }
        XCTAssertEqual(ordered.count, 3, "All 3 ticks (primary + 2 queued follow-ups) must deliver via onResult")
        XCTAssertEqual(ordered.map(\.evaluatedText), [
            "第一段查询",
            "第一段查询然后第二段",
            "第一段查询然后第二段再加第三段",
        ])
        XCTAssertEqual(ordered.map(\.evaluationSequence), [1, 2, 3])
        XCTAssertTrue(ordered[0].elapsedMs < ordered[1].elapsedMs && ordered[1].elapsedMs < ordered[2].elapsedMs)

        // 2. Shielded logical timeout ordering guard: Tick #1 timeout verdict MUST precede Tick #2 follow-up.
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if !raw.contains("后续内容") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 120)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 10)
        }
        let timeoutClock = DecisionFakeClock(start: 8000.0)
        let timeoutClient = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_TIMEOUT_MS": "40",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { timeoutClock.now }
        )
        let tStart = timeoutClock.now
        let timeoutDelivered = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        timeoutClock.advance(ms: 1300)
        let tFirst = await timeoutClient.evaluate(
            snapshot: .init(
                speechChainID: "c_timeout_order",
                combinedText: "首条超时内容",
                chainStartedAtMonotonic: tStart,
                timestampMonotonic: timeoutClock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in timeoutDelivered.withLock { $0.append(res) } }
        )
        XCTAssertEqual(tFirst?.abstainReason, "timeout")
        timeoutClock.advance(ms: 450)
        _ = await timeoutClient.evaluate(
            snapshot: .init(
                speechChainID: "c_timeout_order",
                combinedText: "首条超时内容然后后续内容",
                chainStartedAtMonotonic: tStart,
                timestampMonotonic: timeoutClock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in timeoutDelivered.withLock { $0.append(res) } }
        )
        let timeoutDrained = await waitUntil(timeoutSeconds: 1.5) {
            timeoutDelivered.withLock { $0.count == 2 }
        }
        XCTAssertTrue(timeoutDrained)
        let timeoutSeq = timeoutDelivered.withLock { $0 }
        XCTAssertEqual(timeoutSeq[0].abstainReason, "timeout")
        XCTAssertEqual(timeoutSeq[1].outcome, .dispatchEarly)
        XCTAssertLessThan(timeoutSeq[0].evaluationSequence, timeoutSeq[1].evaluationSequence)
        XCTAssertLessThan(timeoutSeq[0].elapsedMs, timeoutSeq[1].elapsedMs)

        // 3. End-to-end DesktopSession `events.jsonl` verification: queued follow-ups never invert
        //    `voice.cloud_decision_tick` order in the telemetry log.
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if raw.contains("阶段四") {
                return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 10)
            }
            return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 85)
        }
        let sessionClock = DecisionFakeClock(start: 9000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: [
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
            ],
            clock: sessionClock,
            telemetryURL: telemetryURL,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_order_e2e")
        sessionClock.advance(ms: 1200)
        session.dispatchEventForTesting(.userTranscript("阶段一查询", isFinal: false), telemetryUtteranceID: "u_order_e2e")
        let p1 = await waitUntil { MockDecisionHTTPProtocol.postRequests.count == 1 }
        XCTAssertTrue(p1)

        // Queue phase 2 while phase 1 (85ms) is in flight -> previously inverted [phase 2, phase 1]!
        sessionClock.advance(ms: 450) // +1650ms
        session.dispatchEventForTesting(.userTranscript("阶段一查询然后阶段二", isFinal: false), telemetryUtteranceID: "u_order_e2e")
        let p2 = await waitUntil(timeoutSeconds: 1.5) { MockDecisionHTTPProtocol.postRequests.count == 2 }
        XCTAssertTrue(p2)

        // Queue phase 3 while phase 2 (85ms) is in flight, then phase 4 while phase 3 is in flight.
        sessionClock.advance(ms: 450) // +2100ms
        session.dispatchEventForTesting(.userTranscript("阶段一查询然后阶段二再加阶段三", isFinal: false), telemetryUtteranceID: "u_order_e2e")
        let p3 = await waitUntil(timeoutSeconds: 1.5) { MockDecisionHTTPProtocol.postRequests.count == 3 }
        XCTAssertTrue(p3)

        sessionClock.advance(ms: 450) // +2550ms
        session.dispatchEventForTesting(.userTranscript("阶段一查询然后阶段二再加阶段三最后阶段四", isFinal: false), telemetryUtteranceID: "u_order_e2e")

        let allTicksLogged = await waitUntil(timeoutSeconds: 2.0) {
            session.telemetry.flush()
            let recs = (try? self.readTelemetryRecords(at: telemetryURL)) ?? []
            return recs.filter { ($0["name"] as? String) == "voice.cloud_decision_tick" }.count == 4
        }
        XCTAssertTrue(allTicksLogged, "Expected all 4 decision ticks to be logged in events.jsonl")

        session.telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let ticks = records.filter { ($0["name"] as? String) == "voice.cloud_decision_tick" }
        XCTAssertEqual(ticks.count, 4)

        let evalSeqs = ticks.compactMap { ($0["eval_seq"] as? NSNumber)?.uint64Value }
        let elapsedValues = ticks.compactMap { ($0["elapsed_ms"] as? NSNumber)?.doubleValue }
        XCTAssertEqual(evalSeqs.count, 4)
        XCTAssertEqual(elapsedValues.count, 4)
        for idx in 1..<ticks.count {
            XCTAssertGreaterThan(
                evalSeqs[idx],
                evalSeqs[idx - 1],
                "voice.cloud_decision_tick eval_seq must be strictly monotonic (zero inversions): \(evalSeqs)"
            )
            XCTAssertGreaterThanOrEqual(
                elapsedValues[idx],
                elapsedValues[idx - 1],
                "voice.cloud_decision_tick elapsed_ms must never invert within a chain: \(elapsedValues)"
            )
        }
        XCTAssertEqual(ticks.last?["outcome"] as? String, "dispatch_early")
    }

    @MainActor
    func testIssue158Branch3ReplanNeverReinjectsSupersededPartialIntoPromptOrUnactedBuffer() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 9500.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // Part A: Single-utterance zero-tool early turn `"Search Alice"` superseded by `"Search Bob"` (`branch3_cancel_replan`).
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u158_single")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "u158_single")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await responsesRecorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        // Deliver contradicting Final while early turn has executed 0 tools (`isUnactedVoiceTurn == true`).
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u158_single")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true), telemetryUtteranceID: "u158_single")

        let h1Cancelled = await waitUntil { await h1.isTerminated }
        XCTAssertTrue(h1Cancelled)
        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent)

        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Branch-3 replan must leave unactedVoiceBuffer empty")
        let req2UserText = try await responsesRecorder.userMessageText(at: 1)
        let req2RawBody = await responsesRecorder.rawBodyText(at: 1)
        XCTAssertTrue(req2UserText.contains("Search Bob"))
        XCTAssertFalse(req2UserText.contains("Search Alice"), "Superseded early partial must NEVER appear in replan prompt")
        XCTAssertFalse(req2RawBody.contains("Search Alice"), "Superseded early partial must NEVER appear in outbound model payload")
        XCTAssertFalse(req2UserText.contains("[Earlier unexecuted voice]"), "Branch-3 replan must NOT coalesce discarded partial as unexecuted voice")

        let rawH2 = await responsesRecorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_158_single", deltas: ["stop\n"]))
        await h2.finish()
        let singleDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(singleDone)

        // Part B: Multi-segment chain `"Open Mail"` (u158_m1) + `"Search Alice"` (u158_m2) -> rewrite `"Search Bob"`.
        clock.advance(ms: 2500)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u158_m1")
        clock.advance(ms: 500)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u158_m1")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u158_m2")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("Open Mail", isFinal: true), telemetryUtteranceID: "u158_m1")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "u158_m2")
        let req3Sent = await waitUntil { await responsesRecorder.requestCount() == 3 }
        XCTAssertTrue(req3Sent)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u158_m2")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true), telemetryUtteranceID: "u158_m2")
        let req4Sent = await waitUntil { await responsesRecorder.requestCount() == 4 }
        XCTAssertTrue(req4Sent)

        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        let req4UserText = try await responsesRecorder.userMessageText(at: 3)
        XCTAssertTrue(req4UserText.contains("Open Mail"))
        XCTAssertTrue(req4UserText.contains("Search Bob"))
        XCTAssertFalse(req4UserText.contains("Search Alice"))
        XCTAssertFalse(req4UserText.contains("[Earlier unexecuted voice]"))

        let rawH4 = await responsesRecorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(sseCompletedPayload(responseID: "resp_158_multi", deltas: ["stop\n"]))
        await h4.finish()
        let multiDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(multiDone)

        session.telemetry.flush()
        let records = try readTelemetryRecords(at: telemetryURL)
        let coalesced = records.filter { ($0["name"] as? String) == "voice.unacted_coalesced" }
        XCTAssertTrue(coalesced.isEmpty, "Superseded Branch-3 replan must NEVER emit voice.unacted_coalesced for discarded early partial")
        let turnStarts = records.filter { ($0["name"] as? String) == "turn.start" }
        XCTAssertEqual(turnStarts.count, 4)
        XCTAssertEqual(turnStarts[1]["prompt"] as? String, "Search Bob")
        XCTAssertEqual(turnStarts[1]["utterance_ids"] as? [String], ["u158_single"])
        XCTAssertEqual(turnStarts[3]["prompt"] as? String, "Open Mail Search Bob")
        XCTAssertEqual(turnStarts[3]["utterance_ids"] as? [String], ["u158_m1", "u158_m2"])
    }

    @MainActor
    func testIssue153FollowUpAtomicallyBindsSnapshotAndHandlerAcrossConcurrentCaller() async throws {
        let clock = DecisionFakeClock(start: 10_000.0)
        MockDecisionHTTPProtocol.reset { req in
            let raw = String(decoding: req.bodyData, as: UTF8.self)
            if raw.contains("阶段一") && !raw.contains("阶段二") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 40)
            }
            if raw.contains("阶段二") && !raw.contains("阶段三") {
                return .json(statusCode: 200, body: Self.holdResponseJSON, delayMs: 120)
            }
            return .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON, delayMs: 15)
        }
        let client = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_CADENCE_MS": "400",
                "SKYDIVE_DECISION_API_KEY": "test-key",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            monotonicNowProvider: { clock.now }
        )

        let chainStart = clock.now
        let deliveredA = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        let deliveredB = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        let deliveredC = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())
        let deliveredRejectedD = OSAllocatedUnfairLock(initialState: [CloudDecisionResult]())

        // Caller A starts primary tick #1 (40ms delay).
        clock.advance(ms: 1200)
        async let evalA = client.evaluate(
            snapshot: .init(
                speechChainID: "c_atomic_handler",
                combinedText: "阶段一查询",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in deliveredA.withLock { $0.append(res) } }
        )

        // While A is in flight, Caller B queues follow-up B with its own `onResult` closure.
        let post1Started = await waitUntil(timeoutSeconds: 1.5) { MockDecisionHTTPProtocol.postRequests.count == 1 }
        XCTAssertTrue(post1Started)
        clock.advance(ms: 450)
        let queuedB = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_atomic_handler",
                combinedText: "阶段一查询然后阶段二",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in deliveredB.withLock { $0.append(res) } }
        )
        XCTAssertNil(queuedB)

        // Wait until follow-up B is actively awaiting HTTP (120ms delay).
        let post2Started = await waitUntil(timeoutSeconds: 1.5) { MockDecisionHTTPProtocol.postRequests.count == 2 }
        XCTAssertTrue(post2Started)

        // A Gate-1-rejected caller D must NEVER overwrite any handler.
        let rejectedD = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_atomic_handler",
                combinedText: "短句",
                chainStartedAtMonotonic: clock.now,
                timestampMonotonic: clock.now + 0.1,
                frontmostApp: "Finder"
            ),
            onResult: { res in deliveredRejectedD.withLock { $0.append(res) } }
        )
        XCTAssertNil(rejectedD)

        // While follow-up B is still awaiting network I/O, Caller C arrives with a DIFFERENT `onResult` closure.
        clock.advance(ms: 450)
        let queuedC = await client.evaluate(
            snapshot: .init(
                speechChainID: "c_atomic_handler",
                combinedText: "阶段一查询然后阶段二再加阶段三",
                chainStartedAtMonotonic: chainStart,
                timestampMonotonic: clock.now,
                frontmostApp: "Finder"
            ),
            onResult: { res in deliveredC.withLock { $0.append(res) } }
        )
        XCTAssertNil(queuedC)

        let returnedA = await evalA
        XCTAssertEqual(returnedA?.evaluatedText, "阶段一查询")

        let aList = deliveredA.withLock { $0 }
        let bList = deliveredB.withLock { $0 }
        let cList = deliveredC.withLock { $0 }
        let dList = deliveredRejectedD.withLock { $0 }
        XCTAssertEqual(aList.map(\.evaluatedText), ["阶段一查询"])
        XCTAssertEqual(bList.map(\.evaluatedText), ["阶段一查询然后阶段二"], "In-flight follow-up B must invoke B's own bound handler even after C arrives")
        XCTAssertEqual(cList.map(\.evaluatedText), ["阶段一查询然后阶段二再加阶段三"], "Queued follow-up C must subsequently run and invoke C's own bound handler")
        XCTAssertTrue(dList.isEmpty, "Gate-rejected caller D must never receive verdicts")
        XCTAssertEqual(
            [aList.first?.evaluationSequence, bList.first?.evaluationSequence, cList.first?.evaluationSequence],
            [1, 2, 3]
        )
    }

    @MainActor
    func testIssue153UnifiedMonotonicClockResistsWallClockJumpAndAnonymousPartialTTLDrift() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.holdResponseJSON)
        }
        let monoClock = DecisionFakeClock(start: 500.0)
        let wallClock = DecisionFakeClock(start: 1_700_000_000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: [
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
            ],
            clock: monoClock,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        // Decouple wall clock (`nowProvider`) from monotonic clock (`monotonicNowProvider`).
        session.nowProvider = { wallClock.now }
        session.monotonicNowProvider = { monoClock.now }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // Defer u_mono_1 at mono=500.5 while u_mono_2 continues the same chain.
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mono_1")
        monoClock.advance(ms: 200)
        wallClock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_mono_1")
        monoClock.advance(ms: 200)
        wallClock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mono_2")
        monoClock.advance(ms: 100) // mono=500.5
        wallClock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("保留碎片一", isFinal: true), telemetryUtteranceID: "u_mono_1")

        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_mono_1"])
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, ["保留碎片一"])
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt ?? -1, 500.5, accuracy: 1e-6)
        XCTAssertEqual(session.speechChainTracker.activeChain?.lastDeferredActivityAtMonotonic ?? -1, 500.5, accuracy: 1e-6)

        // Simulate a +1 hour NTP/DST forward wall-clock jump while monotonic time advances only +5s (<= 15s TTL).
        wallClock.advance(ms: 3_600_000)
        monoClock.advance(ms: 5_000) // mono=505.5
        session.dispatchEventForTesting(.userTranscript("继续说第二段", isFinal: false), telemetryUtteranceID: "u_mono_2")

        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_mono_1"], "Forward wall-clock jump must NOT evict buffer fragment within monotonic TTL")
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, ["保留碎片一"])
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt ?? -1, 505.5, accuracy: 1e-6)
        XCTAssertEqual(session.speechChainTracker.activeChain?.lastDeferredActivityAtMonotonic ?? -1, 505.5, accuracy: 1e-6)

        // Simulate a -2 hour backward wall-clock jump while monotonic time advances +5s (mono=510.5).
        wallClock.advance(ms: -7_200_000)
        monoClock.advance(ms: 5_000) // mono=510.5
        session.dispatchEventForTesting(.stablePartialTranscript("继续说第二段详情"), telemetryUtteranceID: "u_mono_2")

        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_mono_1"])
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, ["保留碎片一"])
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt ?? -1, 510.5, accuracy: 1e-6)
        XCTAssertEqual(session.speechChainTracker.activeChain?.lastDeferredActivityAtMonotonic ?? -1, 510.5, accuracy: 1e-6)

        // Anonymous (`utteranceID == nil`) partials arriving while a tracked chain is active MUST NOT extend
        // `unactedVoiceBuffer` past `speechChainTracker`.
        monoClock.advance(ms: 10_000) // mono=520.5 (10s since 510.5)
        session.dispatchEventForTesting(.userTranscript("匿名噪音片段", isFinal: false), telemetryUtteranceID: nil)
        session.dispatchEventForTesting(.stablePartialTranscript("匿名稳定片段"), telemetryUtteranceID: nil)
        XCTAssertEqual(session.unactedVoiceBuffer.lastActivityAt ?? -1, 510.5, accuracy: 1e-6, "Anonymous partial must not extend buffer TTL independently of active chain")
        XCTAssertEqual(session.speechChainTracker.activeChain?.lastDeferredActivityAtMonotonic ?? -1, 510.5, accuracy: 1e-6)

        // Advance +6s (mono=526.5 -> 16s > 15s inactivity since 510.5): BOTH expire together in exact lockstep!
        monoClock.advance(ms: 6_000) // mono=526.5
        session.dispatchEventForTesting(.userTranscript("最新指令", isFinal: false), telemetryUtteranceID: "u_mono_2")
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertFalse(session.hasDeferredPreemptedVoiceFragmentsForTesting)
        XCTAssertEqual(session.speechChainTracker.activeChain?.deferredFragments, [])
        XCTAssertEqual(session.speechChainTracker.activeChain?.utteranceIDs, ["u_mono_2"])
    }

    @MainActor
    func testIssue158SupersedingEarlyTurnPreservesUnrelatedPriorFragmentsAndSyncsDeferredFlag() async throws {
        MockDecisionHTTPProtocol.reset { _ in
            .json(statusCode: 200, body: Self.verifiedCanStartResponseJSON)
        }
        let clock = DecisionFakeClock(start: 11_000.0)
        let responsesRecorder = DecisionResponsesRecorder()
        let (session, state, cleanup) = try makeSessionFixture(
            clock: clock,
            responsesRecorder: responsesRecorder
        )
        defer {
            session.interrupt(playCue: false)
            cleanup()
        }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        // --- Part A: Branch 3 (`branch3_cancel_replan`) preserves unrelated prior unacted fragment ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prior_b3")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_prior_b3")
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prior_gap")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("Prior unfinished draft", isFinal: true), telemetryUtteranceID: "u_prior_b3")
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b3"])
        XCTAssertTrue(session.hasDeferredPreemptedVoiceFragmentsForTesting)

        // Start a brand-new chain after >1.2s pause (within 15s TTL so `u_prior_b3` remains in buffer).
        clock.advance(ms: 4_000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_b3")
        clock.advance(ms: 1_300)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "u_early_b3")
        let req1Sent = await waitUntil { await responsesRecorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)

        // Supersede early turn with `"Search Bob"` -> Branch 3 replan.
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_early_b3")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true), telemetryUtteranceID: "u_early_b3")
        let req2Sent = await waitUntil { await responsesRecorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent)

        let req2Text = try await responsesRecorder.userMessageText(at: 1)
        XCTAssertTrue(req2Text.contains("Search Bob"))
        XCTAssertFalse(req2Text.contains("Search Alice"), "Superseded early partial must NOT appear in replan prompt")
        XCTAssertFalse(req2Text.contains("[Earlier unexecuted voice]"))
        XCTAssertEqual(
            session.unactedVoiceBuffer.entries.map(\.text),
            ["Prior unfinished draft"],
            "Branch 3 superseding early turn must preserve unrelated prior unacted fragment and never re-enqueue Search Alice"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b3"])
        XCTAssertTrue(
            session.hasDeferredPreemptedVoiceFragmentsForTesting,
            "hasDeferredPreemptedVoiceFragments must remain true when unrelated prior fragment survives"
        )

        let rawH2 = await responsesRecorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_158_b3_keep", deltas: ["stop\n"]))
        await h2.finish()
        let b3Done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(b3Done)

        // Completion boundary verification: completing the Branch-3 replanned turn MUST NOT wipe
        // the unrelated prior unacted fragment or desync `hasDeferredPreemptedVoiceFragments`!
        XCTAssertEqual(
            session.unactedVoiceBuffer.entries.map(\.text),
            ["Prior unfinished draft"],
            "Unrelated prior unacted fragment must survive AFTER Branch-3 replan turn completes"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b3"])
        XCTAssertTrue(
            session.hasDeferredPreemptedVoiceFragmentsForTesting,
            "hasDeferredPreemptedVoiceFragments must stay true after Branch-3 replan completes while unrelated fragment remains"
        )

        // A subsequent ordinary voice turn within TTL consumes the surviving prior fragment cleanly,
        // and completing THAT normal turn clears the buffer and flag.
        clock.advance(ms: 1_000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_consume_b3_prior")
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_consume_b3_prior")
        session.dispatchEventForTesting(.userTranscript("Finish draft", isFinal: true), telemetryUtteranceID: "u_consume_b3_prior")
        let reqConsumeSent = await waitUntil { await responsesRecorder.requestCount() == 3 }
        XCTAssertTrue(reqConsumeSent)
        let reqConsumeText = try await responsesRecorder.userMessageText(at: 2)
        XCTAssertTrue(reqConsumeText.contains("[Earlier unexecuted voice]: Prior unfinished draft\n[Latest voice]: Finish draft"))
        let rawHConsume = await responsesRecorder.handle(at: 2)
        let hConsume = try XCTUnwrap(rawHConsume)
        await hConsume.yieldSSE(sseCompletedPayload(responseID: "resp_158_b3_consumed", deltas: ["stop\n"]))
        await hConsume.finish()
        let consumeDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(consumeDone)
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertFalse(session.hasDeferredPreemptedVoiceFragmentsForTesting)

        // --- Part B: Branch 1 (`branch1_completed_continue`) preserves unrelated prior unacted fragment across completion ---
        clock.advance(ms: 2_000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prior_b1")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_prior_b1")
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_prior_b1_gap")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("Prior calendar note", isFinal: true), telemetryUtteranceID: "u_prior_b1")
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b1"])
        XCTAssertTrue(session.hasDeferredPreemptedVoiceFragmentsForTesting)

        clock.advance(ms: 4_000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_early_b1")
        clock.advance(ms: 1_300)
        session.dispatchEventForTesting(.userTranscript("Open Notes then", isFinal: false), telemetryUtteranceID: "u_early_b1")
        let req4Sent = await waitUntil { await responsesRecorder.requestCount() == 4 }
        XCTAssertTrue(req4Sent)

        // Complete early turn BEFORE Final arrives -> Branch 1 path.
        let rawH4 = await responsesRecorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(sseCompletedPayload(responseID: "resp_158_b1_early", deltas: ["stop\n"]))
        await h4.finish()
        let earlyCompleted = await waitUntil { !session.isEarlyPlannerTurnRunningForTesting && session.hasActiveEarlyPlannerTurnForTesting }
        XCTAssertTrue(earlyCompleted)
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b1"])
        XCTAssertTrue(session.hasDeferredPreemptedVoiceFragmentsForTesting)

        // Deliver additive Final -> Branch 1 continuation.
        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_early_b1")
        session.dispatchEventForTesting(.userTranscript("Open Notes then write summary", isFinal: true), telemetryUtteranceID: "u_early_b1")
        let req5Sent = await waitUntil { await responsesRecorder.requestCount() == 5 }
        XCTAssertTrue(req5Sent)

        let req5Obj = try await responsesRecorder.decodedBody(at: 4)
        let req5Text = try await responsesRecorder.userMessageText(at: 4)
        XCTAssertEqual(req5Obj["previous_response_id"] as? String, "resp_158_b1_early")
        XCTAssertTrue(req5Text.contains("Open Notes then write summary"))
        XCTAssertEqual(
            session.unactedVoiceBuffer.entries.map(\.text),
            ["Prior calendar note"],
            "Branch 1 superseding early turn must preserve unrelated prior unacted fragment"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b1"])
        XCTAssertTrue(
            session.hasDeferredPreemptedVoiceFragmentsForTesting,
            "Branch 1 must keep hasDeferredPreemptedVoiceFragments synced to !unactedVoiceBuffer.isEmpty"
        )

        let rawH5 = await responsesRecorder.handle(at: 4)
        let h5 = try XCTUnwrap(rawH5)
        await h5.yieldSSE(sseCompletedPayload(responseID: "resp_158_b1_cont", deltas: ["stop\n"]))
        await h5.finish()
        let b1Done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(b1Done)

        // Completion boundary verification for Branch 1 as well: unrelated prior fragment survives completion!
        XCTAssertEqual(
            session.unactedVoiceBuffer.entries.map(\.text),
            ["Prior calendar note"],
            "Unrelated prior unacted fragment must survive AFTER Branch-1 continuation turn completes"
        )
        XCTAssertEqual(session.unactedVoiceBuffer.retainedUtteranceIDs, ["u_prior_b1"])
        XCTAssertTrue(session.hasDeferredPreemptedVoiceFragmentsForTesting)

        // Expire `u_prior_b1` past 15s inactivity before Part C negative control.
        clock.advance(ms: 16_000)

        // --- Part C: Negative control — chain with ONLY its own deferred fragment clears buffer & flag to false ---
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_own_1")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_own_1")
        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_own_2")
        clock.advance(ms: 100)
        session.dispatchEventForTesting(.userTranscript("Open Mail", isFinal: true), telemetryUtteranceID: "u_own_1")
        clock.advance(ms: 500)
        session.dispatchEventForTesting(.userTranscript("Search Alice", isFinal: false), telemetryUtteranceID: "u_own_2")
        let req6Sent = await waitUntil { await responsesRecorder.requestCount() == 6 }
        XCTAssertTrue(req6Sent)

        clock.advance(ms: 200)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_own_2")
        session.dispatchEventForTesting(.userTranscript("Search Bob", isFinal: true), telemetryUtteranceID: "u_own_2")
        let req7Sent = await waitUntil { await responsesRecorder.requestCount() == 7 }
        XCTAssertTrue(req7Sent)

        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty, "Superseded chain's own deferred fragments must be removed")
        XCTAssertFalse(session.hasDeferredPreemptedVoiceFragmentsForTesting, "hasDeferredPreemptedVoiceFragments must be false when buffer is empty")

        let rawH7 = await responsesRecorder.handle(at: 6)
        let h7 = try XCTUnwrap(rawH7)
        await h7.yieldSSE(sseCompletedPayload(responseID: "resp_158_own_done", deltas: ["stop\n"]))
        await h7.finish()
        let ownDone = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(ownDone)
        XCTAssertTrue(session.unactedVoiceBuffer.isEmpty)
        XCTAssertFalse(session.hasDeferredPreemptedVoiceFragmentsForTesting)
    }

    // MARK: - 14. Local Gemma Semantic Early-Handoff Verifier

    private static func gemmaReplyWithHandoff(
        _ request: MockDecisionHTTPProtocol.RecordedRequest,
        start: Double = 0.9999,
        cancel: Double = 1e-8,
        handoff: Double = 0.96,
        handoffDelayMs: UInt64 = 0,
        handoffHTTPStatus: Int? = nil
    ) -> MockDecisionHTTPProtocol.MockBehavior {
        let body = (try? JSONSerialization.jsonObject(with: request.bodyData)) as? [String: Any]
        switch request.url.path {
        case "/health":
            return .json(statusCode: 200, body: #"{"status":"ok"}"#)
        case "/tokenize":
            let id = body?["content"] as? String == "true" ? 3397 : 4530
            return .json(statusCode: 200, body: "{\"tokens\":[\(id)]}")
        case "/apply-template":
            let messages = body?["messages"] as? [[String: String]]
            let system = messages?.first?["content"] ?? ""
            let prefix: String
            if system.contains("handoff_compatible") {
                prefix = "handoff"
            } else if system.contains("can_start_now") {
                prefix = "start"
            } else {
                prefix = "cancel"
            }
            return .json(statusCode: 200, body: "{\"prompt\":\"\(prefix)$STATE$end\"}")
        case "/completion":
            if body?["id_slot"] as? Int == -1 {
                if let status = handoffHTTPStatus {
                    return .json(statusCode: status, body: #"{"error":"server_error"}"#, delayMs: handoffDelayMs)
                }
                return .json(statusCode: 200, body: """
                    {"tokens_predicted":1,"completion_probabilities":[{"top_probs":[
                        {"id":4530,"prob":\(1 - handoff)},{"id":3397,"prob":\(handoff)},{"id":999,"prob":0.0}]}]}
                    """, delayMs: handoffDelayMs)
            }
            let p = body?["id_slot"] as? Int == 0 ? start : cancel
            return .json(statusCode: 200, body: """
                {"tokens_predicted":1,"completion_probabilities":[{"top_probs":[
                    {"id":4530,"prob":\(1 - p)},{"id":3397,"prob":\(p)}]}]}
                """)
        default:
            XCTFail("Unexpected Decision route: \(request.url.path)")
            return .json(statusCode: 404, body: "{}")
        }
    }

    func testSemanticHandoffVerifierWireContractThresholdCachingAndFailClosedErrors() async throws {
        // 1. Non-local / off backends fail closed with zero HTTP traffic.
        MockDecisionHTTPProtocol.reset()
        let cloudClient = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "cloud",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
                "SKYDIVE_DECISION_ENDPOINT": "https://unit.services.ai.azure.com",
                "SKYDIVE_DECISION_API_KEY": "k",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self]
        )
        XCTAssertFalse(cloudClient.supportsSemanticHandoffVerification)
        let cloudResult = await cloudClient.verifyEarlyHandoffCompatibility(
            dispatchedPartial: "嗯，打开 teams",
            finalTranscript: "打开 teams 然后发消息"
        )
        XCTAssertEqual(cloudResult.verdict, .abstain("non_local_backend"))
        XCTAssertEqual(MockDecisionHTTPProtocol.requestCount, 0)

        // 2. Wire contract, lazy template reuse, app-agnostic system prompt, and 0.80 threshold boundary.
        let probLock = OSAllocatedUnfairLock(initialState: 0.80)
        MockDecisionHTTPProtocol.reset { req in
            let p = probLock.withLock { $0 }
            return Self.gemmaReplyWithHandoff(req, handoff: p)
        }
        let client = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
            ]),
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
        XCTAssertTrue(client.supportsSemanticHandoffVerification)

        // Warm-up must NOT eagerly request the handoff_compatible template.
        await client.warmUp()
        let warmUpTemplates = MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/apply-template" }
        XCTAssertEqual(warmUpTemplates.count, 2)

        // Boundary p == 0.80 -> compatible.
        let atThreshold = await client.verifyEarlyHandoffCompatibility(
            dispatchedPartial: "嗯，打开 teams ，然后给我。",
            finalTranscript: "打开 teams ，然后给我自己发一条消息说。"
        )
        XCTAssertEqual(atThreshold.verdict, .compatible(probability: 0.80))
        XCTAssertEqual(atThreshold.outcomeLabel, "compatible")

        // Second call reuses cached handoff template (still only 3 total /apply-template requests) and p == 0.799 -> incompatible.
        probLock.withLock { $0 = 0.799 }
        let belowThreshold = await client.verifyEarlyHandoffCompatibility(
            dispatchedPartial: "打开 Teams",
            finalTranscript: "打开 Chrome"
        )
        XCTAssertEqual(belowThreshold.verdict, .incompatible(probability: 0.799))
        XCTAssertEqual(belowThreshold.outcomeLabel, "incompatible")

        let allTemplates = MockDecisionHTTPProtocol.requests.filter { $0.url.path == "/apply-template" }
        XCTAssertEqual(allTemplates.count, 3, "Handoff template must be fetched lazily once and cached")
        let handoffTemplateBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(allTemplates.last?.bodyData)) as? [String: Any]
        )
        let messages = try XCTUnwrap(handoffTemplateBody["messages"] as? [[String: String]])
        let systemPrompt = try XCTUnwrap(messages.first?["content"])
        XCTAssertTrue(systemPrompt.contains("handoff_compatible"))
        // Prompt must remain 100% app-agnostic (zero hardcoded app/game names).
        for forbidden in ["Teams", "Chrome", "Safari", "Slack", "WeChat", "Discord", "2048"] {
            XCTAssertFalse(systemPrompt.localizedCaseInsensitiveContains(forbidden), "Verifier prompt must not hardcode '\(forbidden)'")
        }
        XCTAssertEqual(messages.last?["content"], "$STATE$")

        let handoffCompletions = try MockDecisionHTTPProtocol.requests
            .filter { $0.url.path == "/completion" }
            .compactMap { req -> [String: Any]? in
                let obj = try JSONSerialization.jsonObject(with: req.bodyData) as? [String: Any]
                return (obj?["id_slot"] as? Int) == -1 ? obj : nil
            }
        XCTAssertEqual(handoffCompletions.count, 2)
        let firstComp = try XCTUnwrap(handoffCompletions.first)
        XCTAssertEqual(firstComp["cache_prompt"] as? Bool, true)
        XCTAssertEqual(firstComp["n_predict"] as? Int, 1)
        XCTAssertEqual(firstComp["n_probs"] as? Int, 16)
        XCTAssertEqual(firstComp["post_sampling_probs"] as? Bool, true)
        XCTAssertEqual(firstComp["logit_bias"] as? [[Double]], [[3397, 75], [4530, 75]])
        XCTAssertEqual(
            firstComp["prompt"] as? String,
            #"handoff{"early":"嗯，打开 teams ，然后给我。","final":"打开 teams ，然后给我自己发一条消息说。"}end"#
        )

        // 3. Fail-closed on HTTP 500, malformed top_probs, redirect, and tight timeout.
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, handoffHTTPStatus: 500)
        }
        let err500 = await client.verifyEarlyHandoffCompatibility(dispatchedPartial: "a", finalTranscript: "b")
        XCTAssertEqual(err500.verdict, .abstain("local_server_unreachable"))
        XCTAssertFalse(err500.isCompatible)

        MockDecisionHTTPProtocol.reset { req in
            if req.url.path == "/completion" {
                return .json(statusCode: 200, body: #"{"tokens_predicted":1,"completion_probabilities":[{"top_probs":[{"id":3397,"prob":0.2},{"id":4530,"prob":0.1}]}]}"#)
            }
            return Self.gemmaReplyWithHandoff(req)
        }
        let malformed = await client.verifyEarlyHandoffCompatibility(dispatchedPartial: "a", finalTranscript: "b")
        XCTAssertEqual(malformed.verdict, .abstain("invalid_local_completion"))

        MockDecisionHTTPProtocol.reset { req in
            req.url.path == "/completion" ? .redirect(location: "https://example.com") : Self.gemmaReplyWithHandoff(req)
        }
        let redirect = await client.verifyEarlyHandoffCompatibility(dispatchedPartial: "a", finalTranscript: "b")
        XCTAssertEqual(redirect.verdict, .abstain("non_loopback_local_url"))

        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, handoff: 0.99, handoffDelayMs: 300)
        }
        let shortTimeoutClient = CloudDecisionSidecarClient(
            config: EnvConfig(values: [
                "SKYDIVE_DECISION_BACKEND": "local",
                "SKYDIVE_CLOUD_DECISION_MODE": "active",
            ]),
            handoffTimeoutSeconds: 0.08,
            protocolClasses: [MockDecisionHTTPProtocol.self],
            headersProviderOverride: { XCTFail("Unexpected cloud auth"); return [:] }
        )
        let timedOut = await shortTimeoutClient.verifyEarlyHandoffCompatibility(
            dispatchedPartial: "嗯，打开 teams",
            finalTranscript: "打开 teams 然后发消息"
        )
        XCTAssertEqual(timedOut.verdict, .abstain("timeout"))
        XCTAssertEqual(timedOut.outcomeLabel, "abstain_timeout")
        XCTAssertFalse(timedOut.isCompatible)
    }

    @MainActor
    func testSemanticHandoffPromotesFillerRemovalAndHomophoneRewriteAndHandlesMidVerifyCompletion() async throws {
        // Part A: Live incident reproduction — leading filler dropped ("嗯，打开 teams ，然后给我。" ->
        // "打开 teams ，然后给我自己发一条消息说。") promotes to Branch 2 additive continuation without cancelling step 1!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.9999, cancel: 1e-8, handoff: 0.96)
        }
        let clock = DecisionFakeClock(start: 2000.0)
        let recorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        let partialA = "嗯，打开 teams ，然后给我。"
        let finalA = "打开 teams ，然后给我自己发一条消息说。"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_sem_filler")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript(partialA, isFinal: false), telemetryUtteranceID: "u_sem_filler")
        let req1Sent = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        clock.advance(ms: 2150)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_sem_filler")
        session.dispatchEventForTesting(.userTranscript(finalA, isFinal: true), telemetryUtteranceID: "u_sem_filler")
        await session.awaitEarlyHandoffVerificationForTesting()

        let h1Cancelled = await h1.isTerminated
        XCTAssertFalse(h1Cancelled, "Compatible filler-removal rewrite must preserve the in-flight early turn")
        let countDuringStep1 = await recorder.requestCount()
        XCTAssertEqual(countDuringStep1, 1, "Continuation must wait for in-flight early step 1 instead of aborting")

        session.telemetry.flush()
        let handoffA = try XCTUnwrap(readTelemetryRecords(at: telemetryURL).first {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        })
        XCTAssertEqual(handoffA["branch"] as? String, "branch2_queued_continuation")
        XCTAssertEqual(handoffA["semantic_verifier_used"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(handoffA["semantic_same_prob"] as? Double), 0.96, accuracy: 1e-4)
        XCTAssertEqual(handoffA["semantic_outcome"] as? String, "compatible")
        XCTAssertNotNil(handoffA["semantic_latency_ms"] as? Double)
        XCTAssertFalse(String(describing: handoffA).contains("自己发一条消息"), "Telemetry must never leak raw transcript text")

        // Step 1 finishes -> queued additive continuation fires on committed previous_response_id with full Final!
        await h1.yieldSSE(sseCompletedPayload(responseID: "resp_sem_filler_1", deltas: ["stop\n"]))
        await h1.finish()
        let req2Sent = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent)
        let req2Obj = try await recorder.decodedBody(at: 1)
        let req2Text = try await recorder.userMessageText(at: 1)
        XCTAssertEqual(req2Obj["previous_response_id"] as? String, "resp_sem_filler_1")
        XCTAssertTrue(req2Text.contains(finalA))
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_sem_filler_2", deltas: ["stop\n"]))
        await h2.finish()
        _ = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }

        // Part B: Homophone + casing rewrite ("打开 teams 给玉林发消息" -> "打开 Teams 给玉玲发消息说你好") promotes cleanly!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.9999, cancel: 1e-8, handoff: 0.95)
        }
        clock.advance(ms: 2000)
        let partialB = "打开 teams 给玉林发消息"
        let finalB = "打开 Teams 给玉玲发消息说你好"
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_sem_homophone")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript(partialB, isFinal: false), telemetryUtteranceID: "u_sem_homophone")
        let req3Sent = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(req3Sent)
        let rawH3 = await recorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)

        clock.advance(ms: 400)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_sem_homophone")
        session.dispatchEventForTesting(.userTranscript(finalB, isFinal: true), telemetryUtteranceID: "u_sem_homophone")
        await session.awaitEarlyHandoffVerificationForTesting()

        let h3Cancelled = await h3.isTerminated
        XCTAssertFalse(h3Cancelled, "Compatible homophone/casing rewrite must preserve in-flight early turn")
        await h3.yieldSSE(sseCompletedPayload(responseID: "resp_sem_homo_1", deltas: ["stop\n"]))
        await h3.finish()
        let req4Sent = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(req4Sent)
        let req4Obj = try await recorder.decodedBody(at: 3)
        let req4Text = try await recorder.userMessageText(at: 3)
        XCTAssertEqual(req4Obj["previous_response_id"] as? String, "resp_sem_homo_1")
        XCTAssertTrue(req4Text.contains("玉玲发消息说你好"))
        let rawH4 = await recorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(sseCompletedPayload(responseID: "resp_sem_homo_2", deltas: ["stop\n"]))
        await h4.finish()
        _ = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }

        // Part C: Early turn streams `stop` + `response.completed` DURING the async semantic verification window ->
        // 1) `.earlyHandoffVerification` blocks interactive external actions while awaiting,
        // 2) `finalizeResponseTask` waits for verification instead of prematurely completing to `.listening`,
        // 3) once `.compatible` arrives, Branch 2 hands off in-epoch via `branch2_post_completion_continue` with ZERO duplicate dispatch!
        let verifyEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseVerify = AsyncStream<Void>.makeStream()
        defer { releaseVerify.continuation.finish() }
        let clockC = DecisionFakeClock(start: 3000.0)
        let recorderC = DecisionResponsesRecorder()
        let telemetryURLC = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURLC) }
        let (sessionC, stateC, cleanupC) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            localModel: FakeLocalDecision(
                predict: { _ in .scores(start: 0.95, cancel: 0.01) },
                verify: { _, _ in
                    verifyEntered.withLock { $0 = true }
                    for await _ in releaseVerify.stream { break }
                    return .compatible(probability: 0.94)
                }
            ),
            handoffTimeoutSeconds: 2.0,
            clock: clockC,
            telemetryURL: telemetryURLC,
            responsesRecorder: recorderC
        )
        defer { cleanupC() }
        await sessionC.wireRealtimeEventsForTesting()
        stateC.isVoiceActive = true
        stateC.phase = .listening

        sessionC.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_sem_race")
        clockC.advance(ms: 1300)
        sessionC.dispatchEventForTesting(.userTranscript("嗯，打开 teams ，然后给我。", isFinal: false), telemetryUtteranceID: "u_sem_race")
        let reqC1Sent = await waitUntil { await recorderC.requestCount() == 1 }
        XCTAssertTrue(reqC1Sent)
        let rawHC1 = await recorderC.handle(at: 0)
        let hC1 = try XCTUnwrap(rawHC1)

        clockC.advance(ms: 300)
        sessionC.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_sem_race")
        sessionC.dispatchEventForTesting(.userTranscript("打开 teams ，然后给我自己发消息", isFinal: true), telemetryUtteranceID: "u_sem_race")
        let entered = await waitUntil { verifyEntered.withLock { $0 } }
        XCTAssertTrue(entered)
        XCTAssertTrue(
            sessionC.isEarlyHandoffVerificationBlockingForTesting,
            "Running early turn must pause interactive external actions while semantic verification is in flight"
        )

        // Stream response completion while semantic verification is still suspended -> must NOT prematurely finish!
        await hC1.yieldSSE(sseCompletedPayload(responseID: "resp_sem_race_1", deltas: ["stop\n"]))
        await hC1.finish()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(
            sessionC.isEarlyPlannerTurnRunningForTesting,
            "finalizeResponseTask must await semantic verification instead of prematurely completing the early turn"
        )
        XCTAssertNotEqual(stateC.phase, .listening, "Active early turn must not prematurely transition to .listening while verifying")

        // Release verifier -> queues Branch 2 and immediately triggers single in-epoch continuation on previous_response_id!
        releaseVerify.continuation.finish()
        await sessionC.awaitEarlyHandoffVerificationForTesting()
        XCTAssertFalse(sessionC.isEarlyHandoffVerificationBlockingForTesting)
        let reqC2Sent = await waitUntil { await recorderC.requestCount() == 2 }
        XCTAssertTrue(reqC2Sent)
        let reqC2Obj = try await recorderC.decodedBody(at: 1)
        XCTAssertEqual(reqC2Obj["previous_response_id"] as? String, "resp_sem_race_1")
        sessionC.telemetry.flush()
        let handoffsC = try readTelemetryRecords(at: telemetryURLC).filter {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        }
        let queuedHandoffC = try XCTUnwrap(handoffsC.first { ($0["branch"] as? String) == "branch2_queued_continuation" })
        XCTAssertEqual(queuedHandoffC["semantic_verifier_used"] as? Bool, true)
        XCTAssertEqual(queuedHandoffC["semantic_outcome"] as? String, "compatible")
        XCTAssertTrue(
            handoffsC.contains { ($0["branch"] as? String) == "branch2_post_completion_continue" },
            "Awaited finalizeResponseTask must hand off seamlessly via branch2_post_completion_continue"
        )
        let rawHC2 = await recorderC.handle(at: 1)
        let hC2 = try XCTUnwrap(rawHC2)
        await hC2.yieldSSE(sseCompletedPayload(responseID: "resp_sem_race_2", deltas: ["stop\n"]))
        await hC2.finish()
        _ = await waitUntil { stateC.phase == .listening && !sessionC.isCommandRunnerActive }

        // Part D: Early turn already completed BEFORE lexical-rewrite Final arrives -> takes Branch 1 cleanly!
        clockC.advance(ms: 2000)
        sessionC.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_sem_b1")
        clockC.advance(ms: 1300)
        sessionC.dispatchEventForTesting(.userTranscript("嗯，打开日历，然后", isFinal: false), telemetryUtteranceID: "u_sem_b1")
        let reqC3Sent = await waitUntil { await recorderC.requestCount() == 3 }
        XCTAssertTrue(reqC3Sent)
        let rawHC3 = await recorderC.handle(at: 2)
        let hC3 = try XCTUnwrap(rawHC3)
        await hC3.yieldSSE(sseCompletedPayload(responseID: "resp_sem_b1_1", deltas: ["stop\n"]))
        await hC3.finish()
        let b1EarlyDone = await waitUntil { !sessionC.isEarlyPlannerTurnRunningForTesting && sessionC.hasActiveEarlyPlannerTurnForTesting }
        XCTAssertTrue(b1EarlyDone)

        clockC.advance(ms: 200)
        sessionC.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_sem_b1")
        sessionC.dispatchEventForTesting(.userTranscript("打开日历，然后查明天会议", isFinal: true), telemetryUtteranceID: "u_sem_b1")
        await sessionC.awaitEarlyHandoffVerificationForTesting()
        let reqC4Sent = await waitUntil { await recorderC.requestCount() == 4 }
        XCTAssertTrue(reqC4Sent)
        let reqC4Obj = try await recorderC.decodedBody(at: 3)
        XCTAssertEqual(reqC4Obj["previous_response_id"] as? String, "resp_sem_b1_1")
        sessionC.telemetry.flush()
        let b1Handoff = try XCTUnwrap(readTelemetryRecords(at: telemetryURLC).last {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        })
        XCTAssertEqual(b1Handoff["branch"] as? String, "branch1_completed_continue")
        XCTAssertEqual(b1Handoff["semantic_verifier_used"] as? Bool, true)
        XCTAssertEqual(b1Handoff["semantic_outcome"] as? String, "compatible")
        let rawHC4 = await recorderC.handle(at: 3)
        let hC4 = try XCTUnwrap(rawHC4)
        await hC4.yieldSSE(sseCompletedPayload(responseID: "resp_sem_b1_2", deltas: ["stop\n"]))
        await hC4.finish()
    }

    @MainActor
    func testSemanticHandoffNegativeControlsNeverOverrideCancelOrContradictionAndFailClosed() async throws {
        // Pure eligibility gate invariants: explicit cancel, brake, local/cloud correction, tail_negation,
        // literal case_only / internal_punctuation, and mid-token ASCII extensions are NEVER eligible.
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "发消息说迟到5分钟", fullFinal: "等等别发改成10分钟")
                .isSemanticRescueEligible(dispatchedPartial: "发消息说迟到5分钟", fullFinal: "等等别发改成10分钟")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "打开 Teams", fullFinal: "算了")
                .isSemanticRescueEligible(dispatchedPartial: "打开 Teams", fullFinal: "算了")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams", localCorrection: true)
                .isSemanticRescueEligible(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams", lastCloudCancelScore: 0.92)
                .isSemanticRescueEligible(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams 算了别开")
                .isSemanticRescueEligible(dispatchedPartial: "打开 Teams", fullFinal: "打开 Teams 算了别开")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "Type ABC", fullFinal: "Type abc")
                .isSemanticRescueEligible(dispatchedPartial: "Type ABC", fullFinal: "Type abc")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "Send 1.5", fullFinal: "Send 1,5")
                .isSemanticRescueEligible(dispatchedPartial: "Send 1.5", fullFinal: "Send 1,5")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "Search Ann", fullFinal: "Search Anna")
                .isSemanticRescueEligible(dispatchedPartial: "Search Ann", fullFinal: "Search Anna")
        )
        XCTAssertFalse(
            EarlyTurnFinalClassification.classify(dispatchedPartial: "Type 1", fullFinal: "Type 10")
                .isSemanticRescueEligible(dispatchedPartial: "Type 1", fullFinal: "Type 10")
        )

        // Part A: Target change ("打开 Teams" -> "打开 Chrome", p=0.02 < 0.80) stays Branch 3 cancel & replan!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.9999, cancel: 1e-8, handoff: 0.02)
        }
        let clock = DecisionFakeClock(start: 4000.0)
        let recorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }
        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            handoffTimeoutSeconds: 0.08,
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_app")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false), telemetryUtteranceID: "u_neg_app")
        let req1Sent = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(req1Sent)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_app")
        session.dispatchEventForTesting(.userTranscript("打开 Chrome", isFinal: true), telemetryUtteranceID: "u_neg_app")
        await session.awaitEarlyHandoffVerificationForTesting()

        let h1Cancelled = await waitUntil { await h1.isTerminated }
        XCTAssertTrue(h1Cancelled, "Changed app with p < 0.80 must cancel in-flight early turn")
        let req2Sent = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(req2Sent)
        let req2Text = try await recorder.userMessageText(at: 1)
        XCTAssertTrue(req2Text.contains("打开 Chrome"))
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)
        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_neg_app_2", deltas: ["stop\n"]))
        await h2.finish()
        _ = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }

        session.telemetry.flush()
        let handoffApp = try XCTUnwrap(readTelemetryRecords(at: telemetryURL).first {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        })
        XCTAssertEqual(handoffApp["branch"] as? String, "branch3_cancel_replan")
        XCTAssertEqual(handoffApp["reason"] as? String, "lexical_rewrite")
        XCTAssertEqual(handoffApp["semantic_verifier_used"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(handoffApp["semantic_same_prob"] as? Double), 0.02, accuracy: 1e-4)
        XCTAssertEqual(handoffApp["semantic_outcome"] as? String, "incompatible")

        // Part B: HTTP 500 on handoff verification fails CLOSED to Branch 3 cancel & replan!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.9999, cancel: 1e-8, handoffHTTPStatus: 500)
        }
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_500")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("嗯，打开日历", isFinal: false), telemetryUtteranceID: "u_neg_500")
        let req3Sent = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(req3Sent)
        let rawH3 = await recorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)

        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_500")
        session.dispatchEventForTesting(.userTranscript("打开日历看看明天安排", isFinal: true), telemetryUtteranceID: "u_neg_500")
        await session.awaitEarlyHandoffVerificationForTesting()

        let h3Cancelled = await waitUntil { await h3.isTerminated }
        XCTAssertTrue(h3Cancelled, "HTTP 500 during semantic verification must fail closed and cancel early turn")
        let req4Sent = await waitUntil { await recorder.requestCount() == 4 }
        XCTAssertTrue(req4Sent)
        let rawH4 = await recorder.handle(at: 3)
        let h4 = try XCTUnwrap(rawH4)
        await h4.yieldSSE(sseCompletedPayload(responseID: "resp_neg_500_2", deltas: ["stop\n"]))
        await h4.finish()
        _ = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }

        // Part C: Timeout (> 80ms in test fixture) fails CLOSED to Branch 3 cancel & replan!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.9999, cancel: 1e-8, handoff: 0.99, handoffDelayMs: 300)
        }
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_timeout")
        clock.advance(ms: 1300)
        session.dispatchEventForTesting(.userTranscript("嗯，打开备忘录", isFinal: false), telemetryUtteranceID: "u_neg_timeout")
        let req5Sent = await waitUntil { await recorder.requestCount() == 5 }
        XCTAssertTrue(req5Sent)
        let rawH5 = await recorder.handle(at: 4)
        let h5 = try XCTUnwrap(rawH5)

        clock.advance(ms: 300)
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_timeout")
        session.dispatchEventForTesting(.userTranscript("打开备忘录写待办", isFinal: true), telemetryUtteranceID: "u_neg_timeout")
        await session.awaitEarlyHandoffVerificationForTesting()

        let h5Cancelled = await waitUntil { await h5.isTerminated }
        XCTAssertTrue(h5Cancelled, "Timeout during semantic verification must fail closed and cancel early turn")
        let req6Sent = await waitUntil { await recorder.requestCount() == 6 }
        XCTAssertTrue(req6Sent)
        let rawH6 = await recorder.handle(at: 5)
        let h6 = try XCTUnwrap(rawH6)
        await h6.yieldSSE(sseCompletedPayload(responseID: "resp_neg_timeout_2", deltas: ["stop\n"]))
        await h6.finish()
        _ = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }

        session.telemetry.flush()
        let allHandoffs = try readTelemetryRecords(at: telemetryURL).filter {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        }
        XCTAssertEqual(allHandoffs.count, 3)
        XCTAssertEqual(allHandoffs[1]["branch"] as? String, "branch3_cancel_replan")
        XCTAssertEqual(allHandoffs[1]["semantic_outcome"] as? String, "abstain_local_server_unreachable")
        XCTAssertEqual(allHandoffs[2]["branch"] as? String, "branch3_cancel_replan")
        XCTAssertEqual(allHandoffs[2]["semantic_outcome"] as? String, "abstain_timeout")

        // Part D: Explicit brake/correction ("发消息说迟到5分钟" -> "等等别发改成10分钟") NEVER invokes semantic verifier,
        // and user interrupt() during an in-flight semantic verification cancels cleanly without stale replan!
        let verifyCalls = OSAllocatedUnfairLock(initialState: 0)
        let interruptEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseInterrupt = AsyncStream<Void>.makeStream()
        defer { releaseInterrupt.continuation.finish() }
        let clockD = DecisionFakeClock(start: 5000.0)
        let recorderD = DecisionResponsesRecorder()
        let telemetryURLD = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURLD) }
        let (sessionD, stateD, cleanupD) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            localModel: FakeLocalDecision(
                predict: { _ in .scores(start: 0.95, cancel: 0.01) },
                verify: { early, _ in
                    verifyCalls.withLock { $0 += 1 }
                    if early.contains("中断测试") {
                        interruptEntered.withLock { $0 = true }
                        for await _ in releaseInterrupt.stream { break }
                    }
                    return .compatible(probability: 1.0)
                }
            ),
            handoffTimeoutSeconds: 2.0,
            clock: clockD,
            telemetryURL: telemetryURLD,
            responsesRecorder: recorderD
        )
        defer { cleanupD() }
        await sessionD.wireRealtimeEventsForTesting()
        stateD.isVoiceActive = true
        stateD.phase = .listening

        sessionD.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_brake")
        clockD.advance(ms: 1300)
        sessionD.dispatchEventForTesting(.userTranscript("发消息说迟到5分钟", isFinal: false), telemetryUtteranceID: "u_neg_brake")
        let reqD1Sent = await waitUntil { await recorderD.requestCount() == 1 }
        XCTAssertTrue(reqD1Sent)
        let rawHD1 = await recorderD.handle(at: 0)
        let hD1 = try XCTUnwrap(rawHD1)

        clockD.advance(ms: 300)
        sessionD.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_brake")
        sessionD.dispatchEventForTesting(.userTranscript("等等别发改成10分钟", isFinal: true), telemetryUtteranceID: "u_neg_brake")

        let hD1Cancelled = await waitUntil { await hD1.isTerminated }
        XCTAssertTrue(hD1Cancelled)
        XCTAssertEqual(verifyCalls.withLock { $0 }, 0, "Brake/correction Final must NEVER invoke semantic rescue")
        sessionD.telemetry.flush()
        let brakeHandoff = try XCTUnwrap(readTelemetryRecords(at: telemetryURLD).first {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        })
        XCTAssertEqual(brakeHandoff["branch"] as? String, "branch3_cancel_replan")
        XCTAssertEqual(brakeHandoff["semantic_verifier_used"] as? Bool, false)
        // Drain replan if compound_brake_and_steer dispatched one.
        if let hD2 = await recorderD.handle(at: 1) {
            await hD2.yieldSSE(sseCompletedPayload(responseID: "resp_neg_brake_2", deltas: ["stop\n"]))
            await hD2.finish()
            _ = await waitUntil { stateD.phase == .listening && !sessionD.isCommandRunnerActive }
        }

        // User interrupt() during pending semantic verification drops stale verdict cleanly.
        let countBeforeInterruptTest = await recorderD.requestCount()
        clockD.advance(ms: 2000)
        sessionD.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_int")
        clockD.advance(ms: 1300)
        sessionD.dispatchEventForTesting(.userTranscript("嗯，中断测试打开日历", isFinal: false), telemetryUtteranceID: "u_neg_int")
        let reqIntSent = await waitUntil { await recorderD.requestCount() == countBeforeInterruptTest + 1 }
        XCTAssertTrue(reqIntSent)

        clockD.advance(ms: 300)
        sessionD.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_int")
        sessionD.dispatchEventForTesting(.userTranscript("中断测试打开日历看明天", isFinal: true), telemetryUtteranceID: "u_neg_int")
        let enteredInt = await waitUntil { interruptEntered.withLock { $0 } }
        XCTAssertTrue(enteredInt)

        sessionD.interrupt()
        releaseInterrupt.continuation.finish()
        await sessionD.awaitEarlyHandoffVerificationForTesting()
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterInterrupt = await recorderD.requestCount()
        XCTAssertEqual(countAfterInterrupt, countBeforeInterruptTest + 1, "Interrupted semantic verification must never fire a stale continuation or replan")
        XCTAssertFalse(sessionD.hasActiveEarlyPlannerTurnForTesting)
        XCTAssertFalse(sessionD.isEarlyHandoffVerificationBlockingForTesting)

        // Part E: Explicit target-swap override ("打开 Teams" -> "别开 Teams，打开 Chrome") NEVER invokes
        // semantic rescue even when mock verifier returns p=1.0!
        let verifyCallsBeforeSwap = verifyCalls.withLock { $0 }
        let countBeforeSwap = await recorderD.requestCount()
        clockD.advance(ms: 2000)
        sessionD.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_neg_swap")
        clockD.advance(ms: 1300)
        sessionD.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false), telemetryUtteranceID: "u_neg_swap")
        let reqSwap1 = await waitUntil { await recorderD.requestCount() == countBeforeSwap + 1 }
        XCTAssertTrue(reqSwap1)
        let rawHSwap1 = await recorderD.handle(at: countBeforeSwap)
        let hSwap1 = try XCTUnwrap(rawHSwap1)

        clockD.advance(ms: 300)
        sessionD.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_neg_swap")
        sessionD.dispatchEventForTesting(.userTranscript("别开 Teams，打开 Chrome", isFinal: true), telemetryUtteranceID: "u_neg_swap")
        let hSwap1Cancelled = await waitUntil { await hSwap1.isTerminated }
        XCTAssertTrue(hSwap1Cancelled, "Explicit target-swap override must cancel in-flight early turn immediately")
        XCTAssertEqual(
            verifyCalls.withLock { $0 },
            verifyCallsBeforeSwap,
            "Explicit override target swap ('别开 Teams，打开 Chrome') must NEVER invoke semantic verifier"
        )
        if let hSwap2 = await recorderD.handle(at: countBeforeSwap + 1) {
            await hSwap2.yieldSSE(sseCompletedPayload(responseID: "resp_neg_swap_2", deltas: ["stop\n"]))
            await hSwap2.finish()
            _ = await waitUntil { stateD.phase == .listening && !sessionD.isCommandRunnerActive }
        }

        // Part F: New non-inherited `.speechStarted` arriving while semantic verification is awaiting
        // (after early turn already finished) cancels & discards the stale verification so it can NEVER
        // replay onto the newer voice chain!
        let newChainVerifyEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseNewChainVerify = AsyncStream<Void>.makeStream()
        defer { releaseNewChainVerify.continuation.finish() }
        let clockF = DecisionFakeClock(start: 6000.0)
        let recorderF = DecisionResponsesRecorder()
        let telemetryURLF = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURLF) }
        let (sessionF, stateF, cleanupF) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            localModel: FakeLocalDecision(
                predict: { _ in .scores(start: 0.95, cancel: 0.01) },
                verify: { _, _ in
                    newChainVerifyEntered.withLock { $0 = true }
                    for await _ in releaseNewChainVerify.stream { break }
                    return .compatible(probability: 1.0)
                }
            ),
            handoffTimeoutSeconds: 2.0,
            clock: clockF,
            telemetryURL: telemetryURLF,
            responsesRecorder: recorderF
        )
        defer { cleanupF() }
        await sessionF.wireRealtimeEventsForTesting()
        stateF.isVoiceActive = true
        stateF.phase = .listening

        sessionF.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_old_chain")
        clockF.advance(ms: 1300)
        sessionF.dispatchEventForTesting(.userTranscript("嗯，打开日历", isFinal: false), telemetryUtteranceID: "u_old_chain")
        let reqF1 = await waitUntil { await recorderF.requestCount() == 1 }
        XCTAssertTrue(reqF1)
        let rawHF1 = await recorderF.handle(at: 0)
        let hF1 = try XCTUnwrap(rawHF1)
        await hF1.yieldSSE(sseCompletedPayload(responseID: "resp_old_chain_1", deltas: ["stop\n"]))
        await hF1.finish()
        let f1Done = await waitUntil { !sessionF.isEarlyPlannerTurnRunningForTesting && stateF.phase == .listening }
        XCTAssertTrue(f1Done)

        // Old chain Final enters semantic verification while idle -> suspends.
        clockF.advance(ms: 200)
        sessionF.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_old_chain")
        sessionF.dispatchEventForTesting(.userTranscript("打开日历查一下明天", isFinal: true), telemetryUtteranceID: "u_old_chain")
        let fEntered = await waitUntil { newChainVerifyEntered.withLock { $0 } }
        XCTAssertTrue(fEntered)

        // User starts a brand-new non-inherited voice chain (> 1200ms gap, no unacted prior) BEFORE old verify resolves!
        clockF.advance(ms: 2000)
        sessionF.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_new_chain")
        XCTAssertFalse(sessionF.hasActiveEarlyPlannerTurnForTesting)

        // Release old verify with p=1.0 -> MUST be discarded and NEVER dispatch onto the new chain!
        releaseNewChainVerify.continuation.finish()
        await sessionF.awaitEarlyHandoffVerificationForTesting()
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countAfterNewChain = await recorderF.requestCount()
        XCTAssertEqual(countAfterNewChain, 1, "Stale semantic verification from ended chain must NEVER dispatch after a new non-inherited speechStarted")
        sessionF.telemetry.flush()
        let staleHandoffs = try readTelemetryRecords(at: telemetryURLF).filter {
            ($0["name"] as? String) == "voice.early_turn_final_handoff"
        }
        XCTAssertTrue(staleHandoffs.isEmpty, "Cancelled stale verification must not emit a handoff event")

        // Part G: Mid-verify response completion when verifier returns `.incompatible` ->
        // finalizeResponseTask waits for verification, Branch 3 revokes executionPermit & replans cleanly
        // with ZERO out-of-order completion race!
        let incompatEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseIncompat = AsyncStream<Void>.makeStream()
        defer { releaseIncompat.continuation.finish() }
        let clockG = DecisionFakeClock(start: 7000.0)
        let recorderG = DecisionResponsesRecorder()
        let telemetryURLG = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURLG) }
        let (sessionG, stateG, cleanupG) = try makeSessionFixture(
            envExtra: ["SKYDIVE_DECISION_BACKEND": "local"],
            localModel: FakeLocalDecision(
                predict: { _ in .scores(start: 0.95, cancel: 0.01) },
                verify: { _, _ in
                    incompatEntered.withLock { $0 = true }
                    for await _ in releaseIncompat.stream { break }
                    return .incompatible(probability: 0.01)
                }
            ),
            handoffTimeoutSeconds: 2.0,
            clock: clockG,
            telemetryURL: telemetryURLG,
            responsesRecorder: recorderG
        )
        defer { cleanupG() }
        await sessionG.wireRealtimeEventsForTesting()
        stateG.isVoiceActive = true
        stateG.phase = .listening

        sessionG.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_incompat_race")
        clockG.advance(ms: 1300)
        sessionG.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false), telemetryUtteranceID: "u_incompat_race")
        let reqG1 = await waitUntil { await recorderG.requestCount() == 1 }
        XCTAssertTrue(reqG1)
        let rawHG1 = await recorderG.handle(at: 0)
        let hG1 = try XCTUnwrap(rawHG1)

        clockG.advance(ms: 300)
        sessionG.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_incompat_race")
        sessionG.dispatchEventForTesting(.userTranscript("打开 Chrome", isFinal: true), telemetryUtteranceID: "u_incompat_race")
        let gEntered = await waitUntil { incompatEntered.withLock { $0 } }
        XCTAssertTrue(gEntered)
        XCTAssertTrue(sessionG.isEarlyHandoffVerificationBlockingForTesting)

        // Early turn finishes streaming while incompatible verification is pending -> must stay parked, not complete!
        await hG1.yieldSSE(sseCompletedPayload(responseID: "resp_incompat_race_1", deltas: ["stop\n"]))
        await hG1.finish()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(sessionG.isEarlyPlannerTurnRunningForTesting)
        XCTAssertNotEqual(stateG.phase, .listening)

        // Release incompatible verdict -> Branch 3 replans "打开 Chrome" cleanly without out-of-order completeActiveTurn!
        releaseIncompat.continuation.finish()
        await sessionG.awaitEarlyHandoffVerificationForTesting()
        let reqG2 = await waitUntil { await recorderG.requestCount() == 2 }
        XCTAssertTrue(reqG2)
        let reqG2Text = try await recorderG.userMessageText(at: 1)
        XCTAssertTrue(reqG2Text.contains("打开 Chrome"))
        XCTAssertFalse(reqG2Text.contains("[User finished speaking; earlier partial"))
        XCTAssertEqual(stateG.phase, .thinking, "Old epoch finalizeResponseTask must not overwrite Branch 3 replan phase")
        let rawHG2 = await recorderG.handle(at: 1)
        let hG2 = try XCTUnwrap(rawHG2)
        await hG2.yieldSSE(sseCompletedPayload(responseID: "resp_incompat_race_2", deltas: ["stop\n"]))
        await hG2.finish()
        let gDone = await waitUntil { stateG.phase == .listening && !sessionG.isCommandRunnerActive }
        XCTAssertTrue(gDone)
    }

    // MARK: - 15. RT23: Speculative Partial ASR Local Gemma Semantic Rescue, Dictation-Safety & Cancellation

    @MainActor
    func testSpeculativeLexicalRewriteRescuedByLocalGemmaPromotesWithoutMismatchStrike() async throws {
        // Part A: Equivalent leading-filler rewrite ("嗯，打开 teams" -> "打开 teams") promotes existing
        // speculative response directly without fallback and without incrementing speculativeMismatchStreak!
        MockDecisionHTTPProtocol.reset { req in
            Self.gemmaReplyWithHandoff(req, start: 0.10, cancel: 1e-8, handoff: 0.96)
        }
        let clock = DecisionFakeClock(start: 6000.0)
        let recorder = DecisionResponsesRecorder()
        let telemetryURL = makeTelemetryFile()
        defer { try? FileManager.default.removeItem(at: telemetryURL) }

        let (session, state, cleanup) = try makeSessionFixture(
            envExtra: [
                "SKYDIVE_DECISION_BACKEND": "local",
                "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1",
            ],
            clock: clock,
            telemetryURL: telemetryURL,
            responsesRecorder: recorder
        )
        defer { cleanup() }
        await session.wireRealtimeEventsForTesting()
        state.isVoiceActive = true
        state.phase = .listening

        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec_sem_eq")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_spec_sem_eq")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec_sem_eq")
        let specDispatched = await waitUntil { await recorder.requestCount() == 1 }
        XCTAssertTrue(specDispatched)
        let rawH1 = await recorder.handle(at: 0)
        let h1 = try XCTUnwrap(rawH1)

        // Final trims leading filler ("嗯，") -> rescued by local Gemma semantic verifier -> promoted directly!
        session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_spec_sem_eq")
        await session.awaitSpeculativeSemanticVerificationForTesting()
        let promoted = await waitUntil { !session.hasPendingSpeculativeTurnForTesting && state.phase == .thinking }
        XCTAssertTrue(promoted, "Filler-removal lexical_rewrite must promote speculative response via Gemma")
        XCTAssertEqual(session.speculativeMismatchStreak, 0, "Rescued speculative match must NEVER increment mismatch streak")
        let h1Cancelled = await h1.isTerminated
        XCTAssertFalse(h1Cancelled, "Rescued speculative HTTP stream must stay alive and be promoted")
        let countAfterPromote = await recorder.requestCount()
        XCTAssertEqual(countAfterPromote, 1, "Equivalent semantic rescue must NOT send a fallback or redundant Round 2")

        await h1.yieldSSE(sseCompletedPayload(responseID: "resp_spec_sem_eq_1", deltas: ["stop\n"]))
        await h1.finish()
        let doneA = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneA)
        let totalA = await recorder.requestCount()
        XCTAssertEqual(totalA, 1)

        session.telemetry.flush()
        let outcomeA = try XCTUnwrap(readTelemetryRecords(at: telemetryURL).first {
            ($0["name"] as? String) == "speculative.outcome"
        })
        XCTAssertEqual(outcomeA["hit"] as? Bool, true)
        XCTAssertEqual(outcomeA["promotion_kind"] as? String, "semantic_equivalent")
        XCTAssertEqual(outcomeA["semantic_verifier_used"] as? Bool, true)
        XCTAssertEqual(outcomeA["semantic_outcome"] as? String, "compatible")
        XCTAssertEqual(try XCTUnwrap(outcomeA["semantic_same_prob"] as? Double), 0.96, accuracy: 1e-4)

        // Part B: Filler-cleaned prefix + safe additive tail ("嗯，打开 teams" ->
        // "打开 teams，然后给我发一条消息说明天早点来") promotes Step 1 AND continues on previous_response_id!
        clock.advance(ms: 2000)
        session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_spec_sem_add")
        clock.advance(ms: 400)
        session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_spec_sem_add")
        session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_spec_sem_add")
        let specAddDispatched = await waitUntil { await recorder.requestCount() == 2 }
        XCTAssertTrue(specAddDispatched)
        let rawH2 = await recorder.handle(at: 1)
        let h2 = try XCTUnwrap(rawH2)

        let additiveFinal = "打开 teams，然后给我发一条消息说明天早点来"
        session.dispatchEventForTesting(.userTranscript(additiveFinal, isFinal: true), telemetryUtteranceID: "u_spec_sem_add")
        await session.awaitSpeculativeSemanticVerificationForTesting()
        let promotedAdd = await waitUntil { !session.hasPendingSpeculativeTurnForTesting && state.phase == .thinking }
        XCTAssertTrue(promotedAdd)
        XCTAssertEqual(session.speculativeMismatchStreak, 0)

        await h2.yieldSSE(sseCompletedPayload(responseID: "resp_spec_sem_add_1", deltas: ["stop\n"]))
        await h2.finish()
        let continuedAdd = await waitUntil { await recorder.requestCount() == 3 }
        XCTAssertTrue(continuedAdd, "Additive semantic rescue must fire continuation with full Final")
        let req3Obj = try await recorder.decodedBody(at: 2)
        let req3Text = try await recorder.userMessageText(at: 2)
        XCTAssertEqual(req3Obj["previous_response_id"] as? String, "resp_spec_sem_add_1")
        XCTAssertTrue(req3Text.contains(additiveFinal))
        let rawH3 = await recorder.handle(at: 2)
        let h3 = try XCTUnwrap(rawH3)
        await h3.yieldSSE(sseCompletedPayload(responseID: "resp_spec_sem_add_2", deltas: ["stop\n"]))
        await h3.finish()
        let doneB = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
        XCTAssertTrue(doneB)
    }

    @MainActor
    func testSpeculativeSemanticVerifierComparesFullComposedPromptWithPrependedUnactedFragments() async throws {
        // Part A: When speculative inference was dispatched with prepended unacted prior fragments
        // ("打开日历" + "嗯，切到明天"), verifyEarlyHandoffCompatibility MUST receive the full composed
        // apples-to-apples text ("打开日历 嗯，切到明天" vs "打开日历 切到明天"), NOT bare trailing segments!
        do {
            let capturedPairs = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
            let clock = DecisionFakeClock(start: 6500.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { early, final in
                        capturedPairs.withLock { $0.append((early, final)) }
                        return .compatible(probability: 0.96)
                    }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_comp_1")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_comp_1")
            clock.advance(ms: 80)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_comp_2")
            session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: true), telemetryUtteranceID: "u_comp_1")

            clock.advance(ms: 200)
            session.dispatchEventForTesting(.userTranscript("嗯，切到明天", isFinal: false), telemetryUtteranceID: "u_comp_2")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_comp_2")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("切到明天", isFinal: true), telemetryUtteranceID: "u_comp_2")
            await session.awaitSpeculativeSemanticVerificationForTesting()
            let promoted = await waitUntil { !session.hasPendingSpeculativeTurnForTesting && state.phase == .thinking }
            XCTAssertTrue(promoted)
            let pairs = capturedPairs.withLock { $0 }
            XCTAssertEqual(pairs.count, 1)
            XCTAssertEqual(pairs.first?.0, "打开日历 嗯，切到明天")
            XCTAssertEqual(pairs.first?.1, "打开日历 切到明天")
            XCTAssertEqual(session.speculativeMismatchStreak, 0)
            await h1.yieldSSE(sseCompletedPayload(responseID: "resp_comp_sem_1", deltas: ["stop\n"]))
            await h1.finish()
            let done = await waitUntil { state.phase == .listening && !session.isCommandRunnerActive }
            XCTAssertTrue(done)
        }

        // Part B (Cross-fragment dictation safety): When prior fragment introduced a dictation payload
        // ("给我发一条消息说") and trailing segment injected a filler ("呃，明天早点来" -> "明天早点来"),
        // full-text comparison MUST catch the altered dictation payload deterministically with 0 Gemma calls!
        do {
            let verifyCalls = OSAllocatedUnfairLock(initialState: 0)
            let clock = DecisionFakeClock(start: 6600.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyCalls.withLock { $0 += 1 }
                        return .compatible(probability: 0.99)
                    }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_cdict_1")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_cdict_1")
            clock.advance(ms: 80)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_cdict_2")
            session.dispatchEventForTesting(.userTranscript("给我发一条消息说", isFinal: true), telemetryUtteranceID: "u_cdict_1")

            clock.advance(ms: 200)
            session.dispatchEventForTesting(.userTranscript("呃，明天早点来", isFinal: false), telemetryUtteranceID: "u_cdict_2")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_cdict_2")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("明天早点来", isFinal: true), telemetryUtteranceID: "u_cdict_2")
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Cross-fragment dictation filler mismatch must fail closed immediately")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            XCTAssertEqual(verifyCalls.withLock { $0 }, 0, "Full-context dictation guard must reject BEFORE calling Gemma")
            session.interrupt(playCue: false)
        }
    }

    @MainActor
    func testSpeculativeSemanticRescueFailClosedOnIncompatibleTimeoutErrorDictationAndCloudMode() async throws {
        // 1a. Target swap ("打开 Teams" -> "打开 Chrome") -> deterministic 0 ms entity guard rejects BEFORE Gemma!
        do {
            let verifyCalls = OSAllocatedUnfairLock(initialState: 0)
            let clock = DecisionFakeClock(start: 7000.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyCalls.withLock { $0 += 1 }
                        return .incompatible(probability: 0.04)
                    }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_swap")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false), telemetryUtteranceID: "u_swap")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_swap")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 Chrome", isFinal: true), telemetryUtteranceID: "u_swap")
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Target swap must discard speculative response")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2, "Target swap must submit fresh fallback")
            XCTAssertEqual(verifyCalls.withLock { $0 }, 0, "ASCII target swap must fail closed deterministically at 0 ms")
            XCTAssertEqual(session.speculativeMismatchStreak, 1)
            let req2Text = try await recorder.userMessageText(at: 1)
            XCTAssertTrue(req2Text.contains("打开 Chrome"))
            session.interrupt(playCue: false)
        }

        // 1b. Gemma low-score (< 0.80) rejection on an eligible phonetic pair -> discards & falls back.
        do {
            let verifyCalls = OSAllocatedUnfairLock(initialState: 0)
            let clock = DecisionFakeClock(start: 7050.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyCalls.withLock { $0 += 1 }
                        return .incompatible(probability: 0.04)
                    }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_low_score")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("打开提姆斯", isFinal: false), telemetryUtteranceID: "u_low_score")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_low_score")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: true), telemetryUtteranceID: "u_low_score")
            await session.awaitSpeculativeSemanticVerificationForTesting()
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Gemma incompatible verdict must discard speculative response")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            XCTAssertEqual(verifyCalls.withLock { $0 }, 1)
            XCTAssertEqual(session.speculativeMismatchStreak, 1)
            session.interrupt(playCue: false)
        }

        // 2. Verifier timeout -> Fail-Closed discard & fallback.
        do {
            let clock = DecisionFakeClock(start: 7100.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        return .compatible(probability: 0.99)
                    }
                ),
                handoffTimeoutSeconds: 0.05,
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_timeout")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_timeout")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_timeout")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_timeout")
            await session.awaitSpeculativeSemanticVerificationForTesting()
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Timed-out semantic verifier must fail closed")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            XCTAssertEqual(session.speculativeMismatchStreak, 1)
            session.interrupt(playCue: false)
        }

        // 3. Verifier error (.abstain) -> Fail-Closed discard & fallback.
        do {
            let clock = DecisionFakeClock(start: 7200.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in .abstain("local_server_unreachable") }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_err")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_err")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_err")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_err")
            await session.awaitSpeculativeSemanticVerificationForTesting()
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Errored semantic verifier must fail closed")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            session.interrupt(playCue: false)
        }

        // 4. Literal dictation payload alteration ("发消息说，呃，明天早点来吧" -> "发消息说明天早点来吧")
        //    must fail closed deterministically with ZERO Gemma verifier calls!
        do {
            let verifyCalls = OSAllocatedUnfairLock(initialState: 0)
            let clock = DecisionFakeClock(start: 7300.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyCalls.withLock { $0 += 1 }
                        return .compatible(probability: 0.99)
                    }
                ),
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_dict")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(
                .userTranscript("给我发一条消息说，呃，明天早点来吧", isFinal: false),
                telemetryUtteranceID: "u_dict"
            )
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_dict")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(
                .userTranscript("给我发一条消息说明天早点来吧", isFinal: true),
                telemetryUtteranceID: "u_dict"
            )
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Altered dictation payload must fail closed immediately")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            XCTAssertEqual(verifyCalls.withLock { $0 }, 0, "Dictation payload mismatch must be rejected BEFORE calling Gemma")
            let req2Text = try await recorder.userMessageText(at: 1)
            XCTAssertTrue(req2Text.contains("给我发一条消息说明天早点来吧"))
            session.interrupt(playCue: false)
        }

        // 5. Cloud backend (no local Gemma): keeps strict mismatch with zero semantic rescue.
        do {
            let clock = DecisionFakeClock(start: 7400.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "cloud", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_cloud_strict")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_cloud_strict")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_cloud_strict")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_cloud_strict")
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Cloud mode without local Gemma must keep strict match")
            let sent2 = await waitUntil { await recorder.requestCount() == 2 }
            XCTAssertTrue(sent2)
            XCTAssertEqual(session.speculativeMismatchStreak, 1)
            session.interrupt(playCue: false)
        }
    }

    @MainActor
    func testStaleSpeculativeSemanticVerificationCancelledOnSpeechStartedMuteAndReset() async throws {
        // 1. New `speechStarted` arrives mid-await -> cancels stale speculative verification, discards u001
        //    speculative stream (zero stale promotion), AND preserves u001 in continuous chain for u002!
        do {
            let verifyEntered = OSAllocatedUnfairLock(initialState: false)
            let releaseVerify = AsyncStream<Void>.makeStream()
            defer { releaseVerify.continuation.finish() }
            let clock = DecisionFakeClock(start: 8000.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyEntered.withLock { $0 = true }
                        for await _ in releaseVerify.stream { break }
                        return .compatible(probability: 0.97)
                    }
                ),
                handoffTimeoutSeconds: 2.0,
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stale_1")
            let chain1 = try XCTUnwrap(session.speechChainTracker.activeChain?.chainID)
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_stale_1")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_stale_1")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_stale_1")
            let entered = await waitUntil { verifyEntered.withLock { $0 } }
            XCTAssertTrue(entered)

            // Breath pause ends: u_stale_2 starts mid-await!
            clock.advance(ms: 80)
            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_stale_2")
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "New speechStarted must discard pending speculative handle")
            XCTAssertEqual(session.speechChainTracker.activeChain?.chainID, chain1, "u_stale_2 must inherit same continuous chain")
            XCTAssertEqual(session.unactedVoiceBuffer.entries.map(\.text), ["打开 teams"], "u_stale_1 Final must be preserved across breath boundary")

            // Late verifier completion MUST NOT promote or start a stale fallback turn!
            releaseVerify.continuation.finish()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let reqCount = await recorder.requestCount()
            XCTAssertEqual(reqCount, 1, "Cancelled semantic verification must NEVER dispatch stale fallback or promotion")
            XCTAssertEqual(state.phase, .listening)
            XCTAssertEqual(session.speculativeMismatchStreak, 0)
            session.interrupt(playCue: false)
        }

        // 2. Mute arrives mid-await -> cancels stale speculative verification with zero promotion or fallback.
        do {
            let verifyEntered = OSAllocatedUnfairLock(initialState: false)
            let releaseVerify = AsyncStream<Void>.makeStream()
            defer { releaseVerify.continuation.finish() }
            let clock = DecisionFakeClock(start: 8200.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyEntered.withLock { $0 = true }
                        for await _ in releaseVerify.stream { break }
                        return .compatible(probability: 0.97)
                    }
                ),
                handoffTimeoutSeconds: 2.0,
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_mute_1")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_mute_1")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_mute_1")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_mute_1")
            let entered = await waitUntil { verifyEntered.withLock { $0 } }
            XCTAssertTrue(entered)

            session.toggleMute()
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Mute mid-await must discard speculative stream")
            releaseVerify.continuation.finish()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let reqCount = await recorder.requestCount()
            XCTAssertEqual(reqCount, 1, "Muted session must NEVER promote or dispatch fallback")
            XCTAssertEqual(state.phase, .muted)
        }

        // 3. `resetForNextEvalCase()` arrives mid-await -> cancels stale verification with zero promotion or fallback.
        do {
            let verifyEntered = OSAllocatedUnfairLock(initialState: false)
            let releaseVerify = AsyncStream<Void>.makeStream()
            defer { releaseVerify.continuation.finish() }
            let clock = DecisionFakeClock(start: 8400.0)
            let recorder = DecisionResponsesRecorder()
            let (session, state, cleanup) = try makeSessionFixture(
                envExtra: ["SKYDIVE_DECISION_BACKEND": "local", "SKYDIVE_SPECULATIVE_PARTIAL_ASR": "1"],
                localModel: FakeLocalDecision(
                    predict: { _ in .scores(start: 0.1, cancel: 0.0) },
                    verify: { _, _ in
                        verifyEntered.withLock { $0 = true }
                        for await _ in releaseVerify.stream { break }
                        return .compatible(probability: 0.97)
                    }
                ),
                handoffTimeoutSeconds: 2.0,
                clock: clock,
                responsesRecorder: recorder
            )
            defer { cleanup() }
            await session.wireRealtimeEventsForTesting()
            state.isVoiceActive = true
            state.phase = .listening

            session.dispatchEventForTesting(.speechStarted, telemetryUtteranceID: "u_reset_1")
            clock.advance(ms: 300)
            session.dispatchEventForTesting(.userTranscript("嗯，打开 teams", isFinal: false), telemetryUtteranceID: "u_reset_1")
            session.dispatchEventForTesting(.speechStopped, telemetryUtteranceID: "u_reset_1")
            let sent1 = await waitUntil { await recorder.requestCount() == 1 }
            XCTAssertTrue(sent1)
            let rawH1 = await recorder.handle(at: 0)
            let h1 = try XCTUnwrap(rawH1)

            session.dispatchEventForTesting(.userTranscript("打开 teams", isFinal: true), telemetryUtteranceID: "u_reset_1")
            let entered = await waitUntil { verifyEntered.withLock { $0 } }
            XCTAssertTrue(entered)

            await session.resetForNextEvalCase()
            let term1 = await waitUntil { await h1.isTerminated }
            XCTAssertTrue(term1, "Reset mid-await must discard speculative stream")
            releaseVerify.continuation.finish()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let reqCount = await recorder.requestCount()
            XCTAssertEqual(reqCount, 1, "Reset session must NEVER promote or dispatch fallback")
            XCTAssertFalse(session.hasPendingSpeculativeTurnForTesting)
        }
    }
}
