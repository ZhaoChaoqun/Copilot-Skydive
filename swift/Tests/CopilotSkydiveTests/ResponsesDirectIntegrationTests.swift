import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Offline Test Doubles

private final class ThreadSafeBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    func get() -> T {
        withLock { $0 }
    }
}

private actor MockAzureTranscriptionTransport: AzureTranscriptionTransport {
    private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    private var isConnected = false
    private(set) var connectCallCount = 0
    private(set) var receivedAudioChunks: [Data] = []
    private(set) var commitCount = 0
    private(set) var clearCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        self.eventHandler = handler
    }

    func connect() async throws {
        connectCallCount += 1
        isConnected = true
        eventHandler?(.connected(model: "azure-streaming-asr"))
    }

    func disconnect() async {
        isConnected = false
    }

    func connected() async -> Bool {
        isConnected
    }

    func appendAudioPCM16(_ pcmData: Data) async {
        receivedAudioChunks.append(pcmData)
    }

    func commitAudioBuffer() async throws {
        commitCount += 1
    }

    func clearAudioBuffer() async throws {
        clearCount += 1
    }

    func emit(_ event: AzureTranscriptionEvent) {
        eventHandler?(event)
    }
}

private actor ScriptedResponsesRequestRecorder {
    struct RecordedRequest: Sendable {
        let url: String
        let bodyJSONData: Data
    }

    private(set) var requests: [RecordedRequest] = []
    private var queuedPayloads: [[String]]

    init(sseScripts: [[String]]) {
        self.queuedPayloads = sseScripts
    }

    func handle(_ request: URLRequest) -> ResponsesHTTPStreamResponse {
        let bodyData = request.httpBody ?? Data()
        requests.append(RecordedRequest(url: request.url?.absoluteString ?? "", bodyJSONData: bodyData))
        let chunks: [String] = queuedPayloads.isEmpty ? [] : queuedPayloads.removeFirst()

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            for chunk in chunks {
                continuation.yield(Data(chunk.utf8))
            }
            continuation.finish()
        }
        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
    }

    func requestCount() -> Int {
        requests.count
    }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { rec in
            let obj = try JSONSerialization.jsonObject(with: rec.bodyJSONData, options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }
}

// MARK: - ResponsesDirectIntegrationTests

final class ResponsesDirectIntegrationTests: XCTestCase {

    // MARK: - Image & SSE Helpers

    private func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            pixels[idx] = r
            pixels[idx + 1] = g
            pixels[idx + 2] = b
            pixels[idx + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.85) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeCapturedFrame(
        width: Int = 1280,
        height: Int = 720,
        screenWidth: Double = 1280,
        screenHeight: Double = 720,
        r: UInt8 = 235,
        g: UInt8 = 235,
        b: UInt8 = 235,
        thumbByte: UInt8 = 180
    ) throws -> CapturedFrame {
        let cg = try makeSolidImage(width: width, height: height, r: r, g: g, b: b)
        let jpg = try encodeJPEG(cg)
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 1.0
        )
        return CapturedFrame(
            cgImage: cg,
            jpegData: jpg,
            geometry: geom,
            thumbnail: [UInt8](repeating: thumbByte, count: 64),
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: 0
        )
    }

    private func decodeRGBABytes(fromJPEG data: Data) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (width, height, bytes)
    }

    private func countRedPixels(
        in decoded: (width: Int, height: Int, bytes: [UInt8]),
        around centerX: Int,
        centerY: Int,
        radius: Int
    ) -> Int {
        let x0 = max(0, centerX - radius)
        let x1 = min(decoded.width - 1, centerX + radius)
        let y0 = max(0, centerY - radius)
        let y1 = min(decoded.height - 1, centerY + radius)
        var count = 0
        for y in y0...y1 {
            for x in x0...x1 {
                let offset = (y * decoded.width + x) * 4
                let r = Int(decoded.bytes[offset])
                let g = Int(decoded.bytes[offset + 1])
                let b = Int(decoded.bytes[offset + 2])
                if r > 180 && g < 110 && b < 110 {
                    count += 1
                }
            }
        }
        return count
    }

    private func sseEvent(_ eventName: String, payload: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        return "event: \(eventName)\ndata: \(json)\n\n"
    }

    private func makeWireSSEScript(
        responseID: String,
        deltas: [String],
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        reasoningTokens: Int
    ) throws -> [String] {
        var chunks: [String] = []
        chunks.append(try sseEvent("response.created", payload: [
            "type": "response.created",
            "response": ["id": responseID]
        ]))
        for delta in deltas {
            chunks.append(try sseEvent("response.output_text.delta", payload: [
                "type": "response.output_text.delta",
                "delta": delta
            ]))
        }
        let fullText = deltas.joined()
        chunks.append(try sseEvent("response.output_text.done", payload: [
            "type": "response.output_text.done",
            "text": fullText
        ]))
        chunks.append(try sseEvent("response.completed", payload: [
            "type": "response.completed",
            "response": [
                "id": responseID,
                "status": "completed",
                "usage": [
                    "input_tokens": inputTokens,
                    "output_tokens": outputTokens,
                    "input_tokens_details": ["cached_tokens": cachedTokens],
                    "output_tokens_details": ["reasoning_tokens": reasoningTokens]
                ]
            ]
        ]))
        chunks.append("data: [DONE]\n\n")
        return chunks
    }

    private func extractAllInputTexts(from requestBody: [String: Any]) -> String {
        guard let input = requestBody["input"] as? [[String: Any]] else { return "" }
        var texts: [String] = []
        for item in input {
            guard let content = item["content"] as? [[String: Any]] else { continue }
            for part in content {
                if let text = part["text"] as? String {
                    texts.append(text)
                }
            }
        }
        return texts.joined(separator: "\n")
    }

    private func extractLastInputImageJPEG(from requestBody: [String: Any]) -> Data? {
        guard let input = requestBody["input"] as? [[String: Any]] else { return nil }
        var lastData: Data?
        for item in input {
            guard let content = item["content"] as? [[String: Any]] else { continue }
            for part in content {
                guard (part["type"] as? String) == "input_image",
                      let urlString = part["image_url"] as? String,
                      let comma = urlString.firstIndex(of: ",") else { continue }
                let b64 = String(urlString[urlString.index(after: comma)...])
                if let decoded = Data(base64Encoded: b64) {
                    lastData = decoded
                }
            }
        }
        return lastData
    }

    private func makeTelemetryTempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("responses-direct-int-\(UUID().uuidString).jsonl")
    }

    private func readTelemetryRecords(from url: URL) throws -> [[String: Any]] {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    // MARK: - 1. EnvConfig Defaults, Aliases & Guards

    func testEnvConfigResponsesDirectDefaultsAliasesAndGuards() {
        // Canonical backend & legacy aliases always resolve to responses-direct
        for rawBackend in ["responses-direct", "responses", "azure-responses", "responses-direct", "  RESPONSES-DIRECT  ", ""] {
            let cfg = EnvConfig(values: rawBackend.isEmpty ? [:] : ["SKYDIVE_BACKEND": rawBackend])
            XCTAssertEqual(cfg.backend, "responses-direct", "Expected \(rawBackend) to resolve to responses-direct")
            // Keep red crosshair enabled by default
            XCTAssertTrue(cfg.pointerMarkerEnabled)
            // Responses & transcription defaults (append-only screenshots by default for Prompt Cache)
            XCTAssertEqual(cfg.responsesModel, "gpt-4.1")
            XCTAssertEqual(cfg.responsesReasoningEffort, .none)
            XCTAssertNil(cfg.responsesMaxRetainedScreenshots, "Mid-task screenshot pruning must default to nil (disabled) to preserve Azure Prompt Cache")
            XCTAssertEqual(cfg.transcriptionModel, "azure-streaming-asr")
            XCTAssertEqual(cfg.transcriptionVAD, "client_energy")
            XCTAssertEqual(cfg.transcriptionTurnDetectionMode, .clientEnergyVAD)
        }

        // Reasoning effort sanitization: "minimal" -> .none (live endpoint rejects "minimal" with HTTP 400)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("minimal"), .none)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("MINIMAL"), .none)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("none"), .none)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("low"), .low)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("medium"), .medium)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("high"), .high)
        XCTAssertEqual(EnvConfig.parseResponsesReasoningEffort("bogus"), .none)

        let minimalCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_RESPONSES_REASONING_EFFORT": "minimal"
        ])
        XCTAssertEqual(minimalCfg.responsesReasoningEffort, .none)

        // Max screenshots opt-in clamping (0/negative/off disables pruning; positive ints clamp to 1...64)
        XCTAssertNil(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "0"]).responsesMaxRetainedScreenshots)
        XCTAssertNil(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "-3"]).responsesMaxRetainedScreenshots)
        XCTAssertNil(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "off"]).responsesMaxRetainedScreenshots)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "4"]).responsesMaxRetainedScreenshots, 4)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "99"]).responsesMaxRetainedScreenshots, ResponsesConversationWindow.maxAllowedRetainedScreenshots)

        // VAD mode parsing
        XCTAssertEqual(
            EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_VAD": "server_vad"]).transcriptionTurnDetectionMode,
            .serverVAD(type: "server_vad", silenceDurationMs: 200)
        )
        XCTAssertEqual(
            EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_VAD": "azure_semantic_vad"]).transcriptionTurnDetectionMode,
            .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200)
        )
        XCTAssertEqual(
            EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_VAD": "manual"]).transcriptionTurnDetectionMode,
            .manualCommit
        )
        XCTAssertEqual(
            EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_VAD": "client_energy"]).transcriptionTurnDetectionMode,
            .clientEnergyVAD
        )
    }

    // MARK: - 2. AuthProvider Prewarm & App/Session Transport Factory

    @MainActor
    func testAuthPrewarmAndTransportFactoryForResponsesDirect() throws {
        // Entra prewarm targets https://cognitiveservices.azure.com for responses-direct without API key
        let entraCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com"
        ])
        XCTAssertEqual(
            AuthProvider.prewarmTargetIdentifier(for: entraCfg),
            "https://cognitiveservices.azure.com"
        )

        // Also prewarms Cognitive Services when only SKYDIVE_TRANSCRIPTION_URL is configured
        let sttOnlyCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_TRANSCRIPTION_URL": "wss://demo-responses.cognitiveservices.azure.com/voice-live/realtime?api-version=2025-10-01&intent=transcription"
        ])
        XCTAssertEqual(
            AuthProvider.prewarmTargetIdentifier(for: sttOnlyCfg),
            "https://cognitiveservices.azure.com"
        )

        // API-key config needs no Entra prewarm
        let apiKeyCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        XCTAssertNil(AuthProvider.prewarmTargetIdentifier(for: apiKeyCfg))

        // AgentSession.makeDefaultTransport returns ResponsesVoiceDirectTransport
        let transport = AgentSession.makeDefaultTransport(
            config: apiKeyCfg,
            auth: AuthProvider(config: apiKeyCfg)
        )
        XCTAssertTrue(transport is ResponsesVoiceDirectTransport)

        // System prompt embeds Skydive-Wire v1 protocol
        let wirePrompt = ResponsesVoiceDirectTransport.makeSystemInstructions(config: apiKeyCfg)
        XCTAssertTrue(wirePrompt.contains("[SKYDIVE-WIRE v1 PROTOCOL]"))

        // AgentSession sets backendLabel to "Responses Direct (<model>)"
        let customModelCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_RESPONSES_MODEL": "gpt-4.1",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let state = AppState()
        let store = try TaskStore(inMemory: true)
        _ = AgentSession(state: state, config: customModelCfg, realtime: transport, taskStore: store, autoSessionRecording: false)
        XCTAssertEqual(state.backendLabel, "Responses Direct (gpt-4.1)")
    }

    // MARK: - 3. Composite Audio Forwarding & Event Bridging

    func testCompositeTransportForwardsAudioAndBridgesTranscriptionEvents() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let mockSTT = MockAzureTranscriptionTransport()
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [])
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let collected = ThreadSafeBox<[RealtimeEvent]>([])
        let doneExp = expectation(description: "All bridged events delivered")
        await composite.setEventHandler { event in
            let count = collected.withLock { list -> Int in
                list.append(event)
                return list.count
            }
            if count >= 7 {
                doneExp.fulfill()
            }
        }

        try await composite.connect()
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        await composite.appendAudioPCM16(pcm)

        await mockSTT.emit(.speechStarted)
        await mockSTT.emit(.intermediateHypothesis("你好"))
        await mockSTT.emit(.delta("世界"))
        await mockSTT.emit(.speechStopped)
        await mockSTT.emit(.completed(itemID: "item-1", transcript: "你好世界"))
        await mockSTT.emit(.error(code: "stt_err", message: "boom"))

        await fulfillment(of: [doneExp], timeout: 3.0)

        let audioChunks = await mockSTT.receivedAudioChunks
        XCTAssertEqual(audioChunks, [pcm])

        let events = collected.get()
        // Verify exact bridged sequence after `.connected`
        guard events.count >= 7 else {
            return XCTFail("Expected at least 7 events, got \(events.count)")
        }
        if case .connected(let backend) = events[0] {
            XCTAssertEqual(backend, "Responses Direct (gpt-4.1)")
        } else {
            XCTFail("Expected .connected first, got \(events[0])")
        }
        if case .speechStarted = events[1] {} else { XCTFail("Expected .speechStarted, got \(events[1])") }
        if case .userTranscript(let text, let isFinal) = events[2] {
            XCTAssertEqual(text, "你好")
            XCTAssertFalse(isFinal)
        } else {
            XCTFail("Expected non-final hypothesis, got \(events[2])")
        }
        if case .userTranscript(let text, let isFinal) = events[3] {
            XCTAssertEqual(text, "你好世界")
            XCTAssertFalse(isFinal)
        } else {
            XCTFail("Expected non-final delta, got \(events[3])")
        }
        if case .speechStopped = events[4] {} else { XCTFail("Expected .speechStopped, got \(events[4])") }
        if case .userTranscript(let text, let isFinal) = events[5] {
            XCTAssertEqual(text, "你好世界")
            XCTAssertTrue(isFinal)
        } else {
            XCTFail("Expected final transcript, got \(events[5])")
        }
        if case .error(let msg) = events[6] {
            XCTAssertTrue(msg.contains("stt_err"))
            XCTAssertTrue(msg.contains("boom"))
        } else {
            XCTFail("Expected .error, got \(events[6])")
        }
    }

    // MARK: - 4. Full Offline Pipeline: Hypothesis -> Completed -> Wire Click + Crosshair + Telemetry

    @MainActor
    func testFullOfflinePipelineWireClickCrosshairAndResponsesUsageTelemetry() async throws {
        let eventsURL = makeTelemetryTempFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "1"
        ])

        let sseScript = try makeWireSSEScript(
            responseID: "resp_wire_1",
            deltas: ["click 640 ", "360\n", "say 好了\n", "done\n"],
            inputTokens: 1200,
            cachedTokens: 900,
            outputTokens: 42,
            reasoningTokens: 0
        )
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [sseScript])
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let preFrame = try makeCapturedFrame(r: 245, g: 245, b: 245, thumbByte: 100)
        let postFrame = try makeCapturedFrame(r: 245, g: 245, b: 245, thumbByte: 210)
        let postOriginalBytes = Data(postFrame.jpegData)

        let captureCount = ThreadSafeBox<Int>(0)
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])
        let toolRecords = ThreadSafeBox<[ToolExecutionRecord]>([])
        let prewarmCapturedExp = expectation(description: "Speculative pre-capture runs on intermediateHypothesis")
        let turnDoneExp = expectation(description: "Turn completes after wire click + say + done")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in
                let idx = captureCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if idx == 1 {
                    prewarmCapturedExp.fulfill()
                }
                return idx == 1 ? preFrame : postFrame
            },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                clickedPoints.withLock { $0.append(pt) }
            },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            lumaChangedHook: { true },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true }
        )
        session.onToolExecuted = { record in
            toolRecords.withLock { $0.append(record) }
        }
        session.onTurnCompleted = { _, _ in
            turnDoneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        // 1. Intermediate hypothesis triggers speculative pre-capture ONLY (0 side-effectful actions, 0 Responses HTTP calls)
        await mockSTT.emit(.intermediateHypothesis("帮我点一下"))
        await fulfillment(of: [prewarmCapturedExp], timeout: 3.0)
        // Give MainActor a brief tick to verify nothing executed prematurely
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(state.liveTranscript, "帮我点一下")
        XCTAssertEqual(clickedPoints.get().count, 0, "Intermediate hypothesis must never execute desktop actions")
        let preFinalRequestCount = await recorder.requestCount()
        XCTAssertEqual(preFinalRequestCount, 0, "Intermediate hypothesis must not call ResponsesClient")

        // 2. Speech stopped waits for final transcript (still 0 Responses HTTP calls)
        await mockSTT.emit(.speechStopped)
        try await Task.sleep(nanoseconds: 50_000_000)
        let afterStopRequestCount = await recorder.requestCount()
        XCTAssertEqual(afterStopRequestCount, 0, "speechStopped on responses-direct must wait for final transcript")

        // 3. Completed final transcript attaches fresh JPEG and runs full SkydiveWire pipeline
        await mockSTT.emit(.completed(itemID: "item_click", transcript: "帮我点一下屏幕中间"))
        await fulfillment(of: [turnDoneExp], timeout: 5.0)

        // Verify Responses HTTP request payload
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 1, "Single turn with `done` should send exactly 1 Responses request")
        XCTAssertEqual(bodies[0]["model"] as? String, "gpt-4.1")
        XCTAssertNil(bodies[0]["tools"], ".wire mode must omit function_call tools")
        let reasoning0 = try XCTUnwrap(bodies[0]["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoning0["effort"] as? String, "none")
        XCTAssertNotNil(extractLastInputImageJPEG(from: bodies[0]), "Fresh screenshot must be attached to Responses request")

        // Verify immediate SkydiveWire dispatch: click 640 360 + say 好了
        let clicks = clickedPoints.get()
        let executed = toolRecords.get()
        XCTAssertEqual(
            clicks.count,
            1,
            "Expected 1 click; toolRecords=\(executed.map { "\($0.name):ok=\($0.ok):err=\($0.error ?? "nil")" }), answer=\(state.streamingAnswer), lastError=\(state.lastError ?? "nil"), captures=\(captureCount.get())"
        )
        let firstClick = try XCTUnwrap(clicks.first)
        XCTAssertEqual(firstClick.x, 640, accuracy: 0.5)
        XCTAssertEqual(firstClick.y, 360, accuracy: 0.5)
        XCTAssertEqual(state.streamingAnswer, "好了")

        // Verify red crosshair marker on outbound post-click JPEG + clean latestFrame
        let clickEntry = try XCTUnwrap(executed.first(where: { $0.name == "click" }))
        XCTAssertTrue(clickEntry.ok)

        let annotatedJPEG = try XCTUnwrap(session.lastOutboundAnnotatedJPEG)
        let decodedAnnotated = try decodeRGBABytes(fromJPEG: annotatedJPEG)
        let redCount = countRedPixels(in: decodedAnnotated, around: 640, centerY: 360, radius: 18)
        XCTAssertGreaterThan(redCount, 20, "Post-click outbound JPEG must contain vivid red crosshair pixels at (640,360)")
        XCTAssertEqual(postFrame.jpegData, postOriginalBytes, "Original CapturedFrame must stay unmutated")

        // Verify `responses.usage` telemetry event logged with exact usage + reasoning_effort + model
        let records = try readTelemetryRecords(from: eventsURL)
        let responsesUsage = try XCTUnwrap(records.first(where: { ($0["name"] as? String) == "responses.usage" }))
        XCTAssertEqual(responsesUsage["model"] as? String, "gpt-4.1")
        XCTAssertEqual(responsesUsage["reasoning_effort"] as? String, "none")
        XCTAssertEqual(responsesUsage["input_tokens"] as? Int, 1200)
        XCTAssertEqual(responsesUsage["cached_tokens"] as? Int, 900)
        XCTAssertEqual(responsesUsage["output_tokens"] as? Int, 42)
        XCTAssertEqual(responsesUsage["reasoning_tokens"] as? Int, 0)
    }

    // MARK: - 5. Dynamic Dual-Speed Reasoning (`none` -> `low` -> `none` -> `low`)

    @MainActor
    func testDynamicDualSpeedReasoningEscalationAndDropBackAcrossPipeline() async throws {
        let eventsURL = makeTelemetryTempFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "1"
        ])

        // Request 1 (straightforward Turn 1, effort="none"): click 640 360 (no `done` -> triggers continuation)
        //   Because lumaChangedHook returns false, click result carries `"no_effect": true` + red crosshair!
        // Request 2 (retry continuation, escalated effort="low"): say 重试好了\ndone\n
        // Request 3 (straightforward Turn 2, dropped back to effort="none"): say 简单完成\ndone\n
        // Request 4 (multi-step planning Turn 3, escalated effort="low"): say 计划完成\ndone\n
        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_1",
                deltas: ["click 640 360\n"],
                inputTokens: 1000,
                cachedTokens: 0,
                outputTokens: 12,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_2_retry",
                deltas: ["say 重试好了\n", "done\n"],
                inputTokens: 1400,
                cachedTokens: 1000,
                outputTokens: 28,
                reasoningTokens: 18
            ),
            try makeWireSSEScript(
                responseID: "resp_3_fast",
                deltas: ["say 简单完成\n", "done\n"],
                inputTokens: 1500,
                cachedTokens: 1300,
                outputTokens: 14,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_4_plan",
                deltas: ["say 计划完成\n", "done\n"],
                inputTokens: 1650,
                cachedTokens: 1400,
                outputTokens: 24,
                reasoningTokens: 15
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let uniformFrame = try makeCapturedFrame(r: 240, g: 240, b: 240, thumbByte: 150)

        let turn1Done = expectation(description: "Turn 1 (click no_effect -> retry escalation) completes")
        let turn2Done = expectation(description: "Turn 2 (straightforward drop back to none) completes")
        let turn3Done = expectation(description: "Turn 3 (multi-step planning escalation to low) completes")
        let completedTurnCount = ThreadSafeBox<Int>(0)

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in uniformFrame },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 5001) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            lumaChangedHook: { false }, // Forces `"no_effect": true` on Turn 1 click -> triggers retry escalation!
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            let n = completedTurnCount.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 { turn1Done.fulfill() }
            else if n == 2 { turn2Done.fulfill() }
            else if n == 3 { turn3Done.fulfill() }
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        // Turn 1: straightforward command -> click returns no_effect -> auto-retry escalates to "low"
        await mockSTT.emit(.completed(itemID: "t1", transcript: "点一下屏幕中间的按钮"))
        await fulfillment(of: [turn1Done], timeout: 5.0)

        // Turn 2: straightforward command -> drops back to "none"
        await mockSTT.emit(.completed(itemID: "t2", transcript: "看看右上角是什么"))
        await fulfillment(of: [turn2Done], timeout: 5.0)

        // Turn 3: normal command stays at fast "none" (no brittle keyword-based effort escalation)
        await mockSTT.emit(.completed(itemID: "t3", transcript: "先整理桌面然后帮我总结并保存"))
        await fulfillment(of: [turn3Done], timeout: 5.0)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 4, "Expected 4 Responses requests across 3 turns (Turn 1 had 1 retry continuation)")

        let efforts: [String] = try bodies.map { body in
            let reasoning = try XCTUnwrap(body["reasoning"] as? [String: Any])
            return try XCTUnwrap(reasoning["effort"] as? String)
        }
        XCTAssertEqual(
            efforts,
            ["none", "none", "none", "none"],
            "reasoning.effort must stay locked to configured baseline ('none') even on no_effect retries to preserve Azure Prompt Cache"
        )

        // Verify Request 2's outbound continuation image actually carried the red crosshair at (640, 360)
        let continuationJPEG = try XCTUnwrap(extractLastInputImageJPEG(from: bodies[1]))
        let decodedContinuation = try decodeRGBABytes(fromJPEG: continuationJPEG)
        let redPixels = countRedPixels(in: decodedContinuation, around: 640, centerY: 360, radius: 18)
        XCTAssertGreaterThan(redPixels, 20, "Continuation screenshot sent to Responses must contain the red crosshair marker")

        // Verify telemetry recorded all 4 `responses.usage` entries with locked effort="none"
        let records = try readTelemetryRecords(from: eventsURL)
        let usageEvents = records.filter { ($0["name"] as? String) == "responses.usage" }
        XCTAssertEqual(usageEvents.count, 4)
        XCTAssertEqual(usageEvents.compactMap { $0["reasoning_effort"] as? String }, ["none", "none", "none", "none"])
        XCTAssertEqual(usageEvents.compactMap { $0["reasoning_tokens"] as? Int }, [0, 18, 0, 15])
    }

    // MARK: - 6. Mid-Execution Voice Steering (Zero-Keyword-Table, Chain + Task Preserved)

    @MainActor
    func testMidExecutionVoiceSteeringPreservesChainAndActiveTaskCancelsQueuedWireCommandsAndCapturesFreshScreen() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])

        // Request 1 completes as resp_exec_1 with 3 batched clicks (no `done`).
        // Click 1 succeeds immediately; Click 2 blocks briefly while Click 3 stays queued in pendingToolQueue.
        // Mid-execution voice input interrupts during Click 2 -> Request 2 must chain on resp_exec_1!
        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_exec_1",
                deltas: ["click 200 200\n", "click 300 300\n", "click 400 400\n"],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 18,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_steered_2",
                deltas: ["say 好的，改点右下角\n", "done\n"],
                inputTokens: 1100,
                cachedTokens: 850,
                outputTokens: 16,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let initialFrame = try makeCapturedFrame(r: 230, g: 230, b: 230, thumbByte: 80)
        let freshPostInterruptFrame = try makeCapturedFrame(r: 120, g: 180, b: 240, thumbByte: 210)
        let captureFreshFlags = ThreadSafeBox<[Bool]>([])
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])
        let click2EnteredExp = expectation(description: "Second queued click entered execution")
        let steeredTurnDoneExp = expectation(description: "Steered turn completes cleanly")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { fresh in
                captureFreshFlags.withLock { $0.append(fresh) }
                return fresh ? freshPostInterruptFrame : initialFrame
            },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                let count = clickedPoints.withLock { list -> Int in
                    list.append(pt)
                    return list.count
                }
                if count == 2 {
                    click2EnteredExp.fulfill()
                    // Hold inside click #2 long enough for mid-execution voice interruption to land
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            lumaChangedHook: { true },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            steeredTurnDoneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        // Start Turn 1 via voice
        await mockSTT.emit(.completed(itemID: "v1", transcript: "给 Ethan 发条消息"))
        await fulfillment(of: [click2EnteredExp], timeout: 5.0)

        let activeTaskBeforeInterrupt = session.taskStateMachine.snapshot().activeTask?.id
        XCTAssertNotNil(activeTaskBeforeInterrupt)

        // User speaks mid-execution while click #2 is running and click #3 (400, 400) is still queued
        await mockSTT.emit(.completed(itemID: "v2_steer", transcript: "不对，点右下角"))
        await fulfillment(of: [steeredTurnDoneExp], timeout: 5.0)

        // Verify click #3 (400, 400) was cancelled and never executed
        let clicks = clickedPoints.get()
        XCTAssertFalse(
            clicks.contains(where: { abs($0.x - 400) < 1 && abs($0.y - 400) < 1 }),
            "Queued click 400 400 must be cancelled on mid-execution interruption"
        )

        // Verify fresh screenshot (fresh == true) was captured for the steering turn
        XCTAssertTrue(
            captureFreshFlags.get().contains(true),
            "Mid-execution interruption must capture a fresh post-interruption screenshot"
        )

        // Verify active task was kept intact (NOT preempted into a duplicate queued stack)
        let snapshotAfterSteer = session.taskStateMachine.snapshot()
        XCTAssertTrue(
            snapshotAfterSteer.queuedTasks.isEmpty,
            "Mid-execution steering must keep active task instead of preempting into queued duplicate"
        )

        // Verify Request 2 chained onto Request 1's server response ID with factual executed/skipped prefix
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2, "Expected 2 Responses requests: initial turn + steered turn")
        XCTAssertEqual(
            bodies[1]["previous_response_id"] as? String,
            "resp_exec_1",
            "Mid-execution voice interruption must preserve previous_response_id chain"
        )
        let req2JSON = String(
            data: try JSONSerialization.data(withJSONObject: bodies[1], options: [.withoutEscapingSlashes]),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(req2JSON.contains("[Mid-execution user input"), "Steered request must carry factual interruption boundary prefix")
        XCTAssertTrue(req2JSON.contains("[Executed before interruption: click 200 200 (ok)]"), "Steered request must list already-executed commands")
        XCTAssertTrue(req2JSON.contains("[Skipped pending commands: click 400 400]"), "Steered request must list skipped pending commands")
        XCTAssertTrue(req2JSON.contains("不对，点右下角"))
        XCTAssertEqual(
            extractLastInputImageJPEG(from: bodies[1]),
            freshPostInterruptFrame.jpegData,
            "Steered request must attach the fresh post-interruption screenshot"
        )
        XCTAssertEqual(state.streamingAnswer, "好的，改点右下角")
    }

    // MARK: - 7. Wire `wait` Captures Fresh Screenshot, Advances Generation, and Records Post Frame

    @MainActor
    func testWireWaitCapturesFreshFrameUpdatesGenerationAndRecordsPostFrame() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-wait-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)
        let sessionRecorder = SessionRecorder(
            config: cfg,
            telemetry: telemetry,
            baseDirectory: tempDir,
            recordingEnabledOverride: true,
            allowInTestEnvironment: true,
            bindTelemetry: false
        )

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_wait_1",
                deltas: ["wait 0.05\n"],
                inputTokens: 800,
                cachedTokens: 0,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_wait_2",
                deltas: ["say 下拉列表已加载\n", "done\n"],
                inputTokens: 900,
                cachedTokens: 700,
                outputTokens: 12,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let preWaitFrame = try makeCapturedFrame(r: 250, g: 250, b: 250, thumbByte: 50)
        let postWaitFrame = try makeCapturedFrame(r: 30, g: 120, b: 210, thumbByte: 220)
        let captureCalls = ThreadSafeBox<[(index: Int, fresh: Bool)]>([])
        let doneExp = expectation(description: "Wait continuation turn completes")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let gate = ActionGate(initialGeneration: 0)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: gate,
            sessionRecorder: sessionRecorder,
            autoSessionRecording: false,
            captureFrameHook: { fresh in
                let idx = captureCalls.withLock { calls -> Int in
                    let next = calls.count + 1
                    calls.append((next, fresh))
                    return next
                }
                return idx == 1 ? preWaitFrame : postWaitFrame
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "wait_turn", transcript: "等下拉列表出现"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        let calls = captureCalls.get()
        XCTAssertGreaterThanOrEqual(calls.count, 2, "wait must trigger a fresh screen capture after sleeping")
        XCTAssertTrue(calls[1].fresh, "wait must call captureScreen(fresh: true)")
        XCTAssertEqual(gate.currentGeneration, 2, "Changed frame after wait must advance ActionGate generation (1 -> 2)")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(
            extractLastInputImageJPEG(from: bodies[1]),
            postWaitFrame.jpegData,
            "Continuation after wait must send the fresh post-wait screenshot, NOT stale pre-wait image"
        )
        let req2Text = extractAllInputTexts(from: bodies[1])
        XCTAssertTrue(req2Text.contains("\"screen_changed\":true"), "Expected screen_changed:true in: \(req2Text)")
        XCTAssertTrue(req2Text.contains("\"frame_generation\":2"), "Expected frame_generation:2 in: \(req2Text)")

        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: sessionRecorder.framesDir.path)
        XCTAssertTrue(
            savedFiles.contains("step-001-post.jpg"),
            "SessionRecorder must record a post-wait screenshot, found: \(savedFiles)"
        )
    }

    // MARK: - 8. Wire `open_app` Drops Stale Batched Coordinate Commands & Logs Telemetry

    @MainActor
    func testWireOpenAppDropsStaleBatchedCoordinateCommandsAndLogsTelemetry() async throws {
        let eventsURL = makeTelemetryTempFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_open_1",
                deltas: [
                    "open_app \"Microsoft Teams\"\n",
                    "click 156 127\n",
                    "double_click 200 200\n",
                    "right_click 300 300\n",
                    "drag 100 100 200 200\n",
                    "scroll 0 -200\n"
                ],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 30,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_open_2",
                deltas: ["say 已切换到 Teams\n", "done\n"],
                inputTokens: 1000,
                cachedTokens: 800,
                outputTokens: 12,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let preFrame = try makeCapturedFrame(r: 235, g: 235, b: 235, thumbByte: 70)
        let postOpenFrame = try makeCapturedFrame(r: 90, g: 100, b: 220, thumbByte: 195)
        let captureIdx = ThreadSafeBox<Int>(0)
        let clickCount = ThreadSafeBox<Int>(0)
        let scrollCount = ThreadSafeBox<Int>(0)
        let openedApps = ThreadSafeBox<[String]>([])
        let doneExp = expectation(description: "Post-open_app continuation completes")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in
                let i = captureIdx.withLock { c -> Int in
                    c += 1
                    return c
                }
                return i == 1 ? preFrame : postOpenFrame
            },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in
                clickCount.withLock { $0 += 1 }
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            openAppHook: { appName in
                openedApps.withLock { $0.append(appName) }
                return .success("Opened \(appName)")
            },
            scrollActionHook: { _, _, _ in
                scrollCount.withLock { $0 += 1 }
            },
            lumaChangedHook: { true },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "open_batch", transcript: "打开 Teams 并点第一个聊天"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        XCTAssertEqual(openedApps.get(), ["Microsoft Teams"])
        XCTAssertEqual(clickCount.get(), 0, "Stale batched click/double_click/right_click after open_app must be dropped")
        XCTAssertEqual(scrollCount.get(), 0, "Stale batched scroll after open_app must be dropped")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        let req2Text = extractAllInputTexts(from: bodies[1])
        XCTAssertTrue(req2Text.contains("\"skipped\":true"), "Dropped coordinate commands must be reported to the model, got: \(req2Text)")
        XCTAssertTrue(req2Text.contains("click 156 127"), "Expected dropped click command in: \(req2Text)")

        let records = try readTelemetryRecords(from: eventsURL)
        let truncated = records.first(where: { ($0["name"] as? String) == "wire.batch_truncated_after_app_switch" })
        XCTAssertNotNil(truncated, "Telemetry must log wire.batch_truncated_after_app_switch")
    }

    // MARK: - 9. Wire `maxToolSteps` Raised to 40, Final Summary-Only Wrap-Up Turn & Fallback Notice

    @MainActor
    func testWireMaxToolStepsDefault40DispatchesFinalSummaryTurnAndIgnoresTools() async throws {
        XCTAssertEqual(AgentSession.defaultMaxToolSteps, 40)

        let eventsURL = makeTelemetryTempFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])

        // Steps 1 & 2 exhaust maxToolSteps (2) without `done`.
        // Step 3 is the final summary-only wrap-up turn: any attempted `.tool` command must be ignored,
        // while the model's multiline `say "..."` + `done` is presented to the user.
        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_step_1",
                deltas: ["say 我正在查看本周三的会议。\n", "wait 0.05\n"],
                inputTokens: 800,
                cachedTokens: 0,
                outputTokens: 12,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_step_2",
                deltas: ["wait 0.05\n"],
                inputTokens: 850,
                cachedTokens: 700,
                outputTokens: 6,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_wrapup_3",
                deltas: [
                    "click 500 500\n",
                    #"say "本周三（12月23日）会议：\n- **11:00–11:25** bi-day voice agent dev sync\n- **14:05–15:00** AI Productivity Series - MAI""# + "\n",
                    "done\n"
                ],
                inputTokens: 900,
                cachedTokens: 750,
                outputTokens: 30,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let frame = try makeCapturedFrame(r: 220, g: 220, b: 220, thumbByte: 100)
        let doneExp = expectation(description: "Turn dispatches one summary-only wrap-up turn and finishes cleanly")
        let executedClicks = ThreadSafeBox<Int>(0)

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            clickActionHook: { _, _, _, _ in
                executedClicks.withLock { $0 += 1 }
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            ensureExternalFocusHook: { true },
            maxToolSteps: 2
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "cap_turn", transcript: "看看本周三有什么会议"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3, "Must dispatch exactly one final summary-only continuation turn after reaching maxToolSteps")
        let wrapUpText = extractAllInputTexts(from: bodies[2])
        XCTAssertTrue(wrapUpText.contains("[Step budget reached]"), "Wrap-up prompt must signal step budget reached")
        XCTAssertTrue(wrapUpText.contains("Do NOT emit any more action commands"))
        XCTAssertEqual(executedClicks.get(), 0, "Any tool command emitted during the wrap-up summary turn must be ignored")
        XCTAssertTrue(state.streamingAnswer.contains("本周三（12月23日）会议："))
        XCTAssertTrue(state.streamingAnswer.contains("\n- **11:00–11:25** bi-day voice agent dev sync"))
        XCTAssertFalse(state.streamingAnswer.contains("已达到本轮最大操作步数"), "Non-empty wrap-up summary must not be overwritten by static fallback")
        XCTAssertTrue(state.showAnswerPlatter)

        let records = try readTelemetryRecords(from: eventsURL)
        XCTAssertNotNil(records.first(where: { ($0["name"] as? String) == "wire.max_tool_steps_reached" }))
        XCTAssertNotNil(records.first(where: { ($0["name"] as? String) == "wire.tool_ignored_in_final_summary" }))
    }

    @MainActor
    func testWireMaxToolStepsEmptyFinalSummaryFallsBackToStaticChineseNotice() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])

        // Request 3 (wrap-up) emits only an ignored tool + bare `done` (empty streamingBuffer) -> static Chinese fallback.
        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_empty_1",
                deltas: ["say 我正在处理。\n", "wait 0.05\n"],
                inputTokens: 700,
                cachedTokens: 0,
                outputTokens: 10,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_empty_2",
                deltas: ["wait 0.05\n"],
                inputTokens: 750,
                cachedTokens: 600,
                outputTokens: 6,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_empty_wrapup_3",
                deltas: ["wait 0.05\n", "done\n"],
                inputTokens: 800,
                cachedTokens: 650,
                outputTokens: 6,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let frame = try makeCapturedFrame(r: 220, g: 220, b: 220, thumbByte: 100)
        let doneExp = expectation(description: "Empty wrap-up turn falls back to static Chinese max-steps notice")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            ensureExternalFocusHook: { true },
            maxToolSteps: 2
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "cap_empty_wrapup", transcript: "一直等"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertTrue(
            state.streamingAnswer.contains("已达到本轮最大操作步数（2 步）"),
            "Empty wrap-up turn must fall back to static Chinese max-steps notice, got: \(state.streamingAnswer)"
        )
        XCTAssertTrue(state.showAnswerPlatter)
        XCTAssertEqual(state.statusText, "已达步数上限")
    }

    // MARK: - 10. Unified End-of-Batch Fresh Screenshot When Batch Has No Post-Action Image

    @MainActor
    func testWireContinuationCapturesFreshFrameWhenBatchHasNoPostActionImage() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_fresh_1",
                deltas: ["list_windows\n"],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_fresh_2",
                deltas: ["task_list\n"],
                inputTokens: 950,
                cachedTokens: 700,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_fresh_3",
                deltas: ["say 已刷新画面并查看任务\n", "done\n"],
                inputTokens: 1000,
                cachedTokens: 800,
                outputTokens: 12,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let frame1 = try makeCapturedFrame(r: 250, g: 250, b: 250, thumbByte: 30)
        let frame2 = try makeCapturedFrame(r: 200, g: 120, b: 60, thumbByte: 90)
        let frame3 = try makeCapturedFrame(r: 50, g: 180, b: 100, thumbByte: 150)
        let frames = [frame1, frame2, frame3]
        let captureCalls = ThreadSafeBox<[(index: Int, fresh: Bool)]>([])
        let doneExp = expectation(description: "list_windows + task_list continuations complete with fresh screenshots")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { fresh in
                let idx = captureCalls.withLock { calls -> Int in
                    let n = calls.count
                    calls.append((n, fresh))
                    return n
                }
                return frames[min(idx, frames.count - 1)]
            },
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            listWindowsHook: { [] }
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "fresh_batch", transcript: "看看窗口和任务列表"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        let calls = captureCalls.get()
        XCTAssertEqual(calls.count, 3, "Expected 3 captures (initial, continuation1, continuation2), got \(calls)")
        XCTAssertTrue(calls[1].fresh, "dispatchWireContinuation after list_windows must capture fresh: true")
        XCTAssertTrue(calls[2].fresh, "dispatchWireContinuation after task_list must capture fresh: true")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[0]), frame1.jpegData)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[1]), frame2.jpegData)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[2]), frame3.jpegData)
    }

    // MARK: - 11. Fail-Fast Wire Batch Truncation After Failed Command & Telemetry

    @MainActor
    func testWireBatchTruncatesFailFastAfterFailedCommandAndLogsTelemetry() async throws {
        let eventsURL = makeTelemetryTempFile()
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_failfast_1",
                deltas: [
                    "open_app \"NoSuchApp\"\n",
                    "type \"should never type\"\n",
                    "hotkey return\n"
                ],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 20,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_failfast_2",
                deltas: ["say 打开应用失败，已停止后续输入\n", "done\n"],
                inputTokens: 1000,
                cachedTokens: 800,
                outputTokens: 12,
                reasoningTokens: 0
            )
        ]

        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxRetainedScreenshots,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let preFrame = try makeCapturedFrame(r: 245, g: 245, b: 245, thumbByte: 60)
        let postFailureFrame = try makeCapturedFrame(r: 180, g: 60, b: 60, thumbByte: 200)
        let captureCalls = ThreadSafeBox<[(index: Int, fresh: Bool)]>([])
        let typedTexts = ThreadSafeBox<[String]>([])
        let pressedKeys = ThreadSafeBox<[String]>([])
        let doneExp = expectation(description: "Fail-fast continuation completes")

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { fresh in
                let idx = captureCalls.withLock { calls -> Int in
                    let n = calls.count
                    calls.append((n, fresh))
                    return n
                }
                return idx == 0 ? preFrame : postFailureFrame
            },
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            openAppHook: { _ in
                .failure(NSError(domain: "Test", code: 404, userInfo: [NSLocalizedDescriptionKey: "Application not found"]))
            },
            typeTextActionHook: { text, _ in
                typedTexts.withLock { $0.append(text) }
                return true
            },
            pressKeysActionHook: { keys, _ in
                pressedKeys.withLock { $0.append(keys) }
                return true
            },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "failfast_turn", transcript: "打开不存在的应用并输入"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        XCTAssertTrue(typedTexts.get().isEmpty, "type after failed open_app must be skipped fail-fast")
        XCTAssertTrue(pressedKeys.get().isEmpty, "hotkey after failed open_app must be skipped fail-fast")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        let req2Text = extractAllInputTexts(from: bodies[1])
        XCTAssertTrue(req2Text.contains("skipped because prior command failed"), "Expected fail-fast skip notice in: \(req2Text)")
        XCTAssertTrue(req2Text.contains("\"skipped\":true"), "Expected skipped:true in: \(req2Text)")
        XCTAssertTrue(req2Text.contains("type \"should never type\""))
        XCTAssertTrue(req2Text.contains("hotkey return"))
        XCTAssertEqual(
            extractLastInputImageJPEG(from: bodies[1]),
            postFailureFrame.jpegData,
            "Continuation after failed command must capture and attach fresh screenshot"
        )
        let calls = captureCalls.get()
        XCTAssertGreaterThanOrEqual(calls.count, 2)
        XCTAssertTrue(calls.last?.fresh == true)

        let records = try readTelemetryRecords(from: eventsURL)
        XCTAssertNotNil(records.first(where: { ($0["name"] as? String) == "wire.batch_truncated_after_failure" }))
    }

    // MARK: - 10. A1 Locked Reasoning Effort & A4 Decoupled Pure-Text / Lazy-Voice Connection

    func testLockedReasoningEffortNeverEscalatesOnErrBlockedNoEffectOrStreamError() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let scripts: [[String]] = [
            // Turn 1: SSE error event
            [try sseEvent("error", payload: ["type": "error", "error": ["message": "transient upstream error"]])],
            // Turn 2: [WIRE_RESULTS] containing [ERR], no_effect, blocked
            try makeWireSSEScript(
                responseID: "resp_err_recovery",
                deltas: ["say ok\n", "done\n"],
                inputTokens: 1200,
                cachedTokens: 1100,
                outputTokens: 10,
                reasoningTokens: 0
            ),
            // Turn 3: subsequent follow-up
            try makeWireSSEScript(
                responseID: "resp_next",
                deltas: ["say done\n", "done\n"],
                inputTokens: 1300,
                cachedTokens: 1200,
                outputTokens: 10,
                reasoningTokens: 0
            )
        ]
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: scripts)
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            reasoningEffort: .none,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        try await composite.connect()
        try await composite.sendUserText("第一步", attachedJPEG: nil, triggerResponse: true)
        try await composite.sendUserText(
            "[WIRE_RESULTS]\n[ERR] click 100 100 -> {\"ok\":false,\"no_effect\":true,\"blocked\":true}",
            attachedJPEG: nil,
            triggerResponse: true
        )
        try await composite.sendUserText("继续下一步", attachedJPEG: nil, triggerResponse: true)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3)
        let efforts = try bodies.map { body -> String in
            let reasoning = try XCTUnwrap(body["reasoning"] as? [String: Any])
            return try XCTUnwrap(reasoning["effort"] as? String)
        }
        XCTAssertEqual(efforts, ["none", "none", "none"], "Effort must stay locked to 'none' across errors and [WIRE_RESULTS] failures")
        let finalEffort = await composite.currentReasoningEffort()
        XCTAssertEqual(finalEffort, .none)
    }

    func testPureTextPathNeverBlocksOnVoiceTranscriptionConnectAndLazyVoiceConnectsOnce() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let sseScript = try makeWireSSEScript(
            responseID: "resp_text_only",
            deltas: ["say 马上完成\n", "done\n"],
            inputTokens: 500,
            cachedTokens: 0,
            outputTokens: 12,
            reasoningTokens: 0
        )
        let prewarmCalls = ThreadSafeBox<Int>(0)
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [sseScript])
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            reasoningEffort: .none,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) },
            prewarmHandlerOverride: { _ in
                prewarmCalls.withLock { $0 += 1 }
                return 200
            }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        // 1. Prewarm HTTP/2 pool & connect + send pure-text request without ever connecting voice STT.
        await composite.prewarmResponsesConnection()
        XCTAssertEqual(prewarmCalls.get(), 1)

        try await composite.connect()
        try await composite.sendUserText("打开备忘录", attachedJPEG: nil, triggerResponse: true)

        let sttConnectsAfterText = await mockSTT.connectCallCount
        let isVoiceConnectedAfterText = await composite.isVoiceTranscriptionConnected()
        let requestCountAfterText = await recorder.requestCount()
        XCTAssertEqual(sttConnectsAfterText, 0, "Pure-text path must NOT invoke transcriptionClient.connect()")
        XCTAssertFalse(isVoiceConnectedAfterText)
        XCTAssertEqual(requestCountAfterText, 1)

        // 2. First audio PCM chunk lazily connects transcriptionClient once and flushes audio in FIFO order.
        let c1 = Data([0x01, 0x02])
        let c2 = Data([0x03, 0x04])
        await composite.appendAudioPCM16(c1)
        await composite.appendAudioPCM16(c2)

        let sttConnectsAfterVoice = await mockSTT.connectCallCount
        let receivedChunks = await mockSTT.receivedAudioChunks
        let isVoiceConnectedAfterAudio = await composite.isVoiceTranscriptionConnected()
        XCTAssertEqual(sttConnectsAfterVoice, 1, "Lazy voice connect must run exactly once")
        XCTAssertTrue(isVoiceConnectedAfterAudio)
        XCTAssertEqual(receivedChunks, [c1, c2])
    }
}
