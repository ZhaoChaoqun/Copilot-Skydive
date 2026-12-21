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
    private(set) var receivedAudioChunks: [Data] = []
    private(set) var commitCount = 0
    private(set) var clearCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        self.eventHandler = handler
    }

    func connect() async throws {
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
        // Canonical backend + all supported aliases
        for rawBackend in ["responses-direct", "responses", "azure-responses", "responses-direct", "  RESPONSES-DIRECT  "] {
            let cfg = EnvConfig(values: ["SKYDIVE_BACKEND": rawBackend])
            XCTAssertTrue(cfg.isResponsesDirectBackend, "Expected \(rawBackend) to activate responses-direct")
            XCTAssertFalse(cfg.isGptLiveBackend)
            // Unset SKYDIVE_COMMAND_PROTOCOL defaults to .wire on responses-direct
            XCTAssertEqual(cfg.commandProtocol, .wire)
            XCTAssertEqual(cfg.commandProtocolMode, .wire)
            // Keep audio muted by default & red crosshair enabled by default
            XCTAssertFalse(cfg.outputAudioEnabled)
            XCTAssertTrue(cfg.pointerMarkerEnabled)
            // Responses & transcription defaults
            XCTAssertEqual(cfg.responsesModel, "gpt-4.1")
            XCTAssertEqual(cfg.responsesReasoningEffort, .none)
            XCTAssertEqual(cfg.responsesMaxScreenshots, 2)
            XCTAssertEqual(cfg.transcriptionModel, "azure-streaming-asr")
            XCTAssertEqual(cfg.transcriptionVAD, "client_energy")
            XCTAssertEqual(cfg.transcriptionTurnDetectionMode, .clientEnergyVAD)
        }

        // Non-responses backends preserve .functionCall default
        for nonResponses in ["voicelive", "gptlive", "openai", ""] {
            let cfg = EnvConfig(values: nonResponses.isEmpty ? [:] : ["SKYDIVE_BACKEND": nonResponses])
            XCTAssertFalse(cfg.isResponsesDirectBackend)
            XCTAssertEqual(cfg.commandProtocol, .functionCall)
        }

        // Explicit SKYDIVE_COMMAND_PROTOCOL overrides responses-direct's .wire default
        let overrideFC = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_COMMAND_PROTOCOL": "function_call"
        ])
        XCTAssertEqual(overrideFC.commandProtocol, .functionCall)
        XCTAssertEqual(overrideFC.commandProtocolMode, .functionCall)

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

        // Max screenshots clamping to 1...6
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "0"]).responsesMaxScreenshots, 1)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "-3"]).responsesMaxScreenshots, 1)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "4"]).responsesMaxScreenshots, 4)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_RESPONSES_MAX_SCREENSHOTS": "99"]).responsesMaxScreenshots, 6)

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

        // System prompt & tool definitions follow .wire vs .functionCall
        let wirePrompt = ResponsesVoiceDirectTransport.makeSystemInstructions(config: apiKeyCfg)
        XCTAssertTrue(wirePrompt.contains("[SKYDIVE-WIRE v1 PROTOCOL]"))
        XCTAssertTrue(ResponsesVoiceDirectTransport.makeToolDefinitions(config: apiKeyCfg).isEmpty)

        let fcCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_COMMAND_PROTOCOL": "function_call"
        ])
        XCTAssertFalse(ResponsesVoiceDirectTransport.makeToolDefinitions(config: fcCfg).isEmpty)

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
            maxRetainedScreenshots: cfg.responsesMaxScreenshots,
            tools: ResponsesVoiceDirectTransport.makeToolDefinitions(config: cfg),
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
            "SKYDIVE_POINTER_MARKER": "1",
            "SKYDIVE_FAST_PATH": "1"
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
            maxRetainedScreenshots: cfg.responsesMaxScreenshots,
            tools: ResponsesVoiceDirectTransport.makeToolDefinitions(config: cfg),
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
        let toolRecords = ThreadSafeBox<[EvalToolCallRecord]>([])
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
            groundElementHook: { _, _, x, y, _, _, _, _, _ in
                let sx = x ?? 640
                let sy = y ?? 360
                return GroundedPoint(
                    screenPoint: CGPoint(x: sx, y: sy),
                    bounds: nil,
                    source: "direct_coord"
                )
            },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            lumaChangedHook: { true },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true },
            clickTargetGateHook: { _, _, _, _ in .allowed }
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

    // MARK: - 5. Voice FastPath Local Interception (0 Responses Calls)

    @MainActor
    func testVoiceFinalTranscriptRunsFastPathLocallyWithZeroResponsesCalls() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_FAST_PATH": "1"
        ])
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [])
        let mockSTT = MockAzureTranscriptionTransport()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: ResponsesVoiceDirectTransport.makeSystemInstructions(config: cfg),
            reasoningEffort: cfg.responsesReasoningEffort,
            maxRetainedScreenshots: cfg.responsesMaxScreenshots,
            tools: [],
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let composite = ResponsesVoiceDirectTransport(
            config: cfg,
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let pressedKeys = ThreadSafeBox<[String]>([])
        let doneExp = expectation(description: "FastPath voice command finishes locally")
        let sampleFrame = try makeCapturedFrame()

        let state = AppState()
        let store = try TaskStore(inMemory: true)
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: composite,
            taskStore: store,
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in sampleFrame },
            frontmostAppHook: { ("Notes", "com.apple.Notes", 3001) },
            pressKeysActionHook: { keys, _ in
                pressedKeys.withLock { $0.append(keys) }
                return true
            },
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true }
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        // Hypothesis must not execute keys
        await mockSTT.emit(.intermediateHypothesis("撤"))
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(pressedKeys.get().isEmpty)

        // Final transcript matches FastPathCommandRouter -> local cmd+z with 0 cloud LLM requests
        await mockSTT.emit(.completed(itemID: "item_fp", transcript: "撤销"))
        await fulfillment(of: [doneExp], timeout: 3.0)

        XCTAssertEqual(pressedKeys.get(), ["cmd+z"])
        let responsesRequests = await recorder.requestCount()
        XCTAssertEqual(responsesRequests, 0, "FastPath voice command must make 0 calls to ResponsesClient")
    }

    // MARK: - 6. Dynamic Dual-Speed Reasoning (`none` -> `low` -> `none` -> `low`)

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
            "SKYDIVE_POINTER_MARKER": "1",
            "SKYDIVE_FAST_PATH": "1"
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
            maxRetainedScreenshots: cfg.responsesMaxScreenshots,
            tools: [],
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
            groundElementHook: { _, _, x, y, _, _, _, _, _ in
                let sx = x ?? 640
                let sy = y ?? 360
                return GroundedPoint(
                    screenPoint: CGPoint(x: sx, y: sy),
                    bounds: nil,
                    source: "direct_coord"
                )
            },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 5001) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
            lumaChangedHook: { false }, // Forces `"no_effect": true` on Turn 1 click -> triggers retry escalation!
            interruptCheckHook: { nil },
            ensureExternalFocusHook: { true },
            clickTargetGateHook: { _, _, _, _ in .allowed }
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

        // Turn 3: multi-step planning command -> escalates to "low"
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
            ["none", "low", "none", "low"],
            "Expected dynamic dual-speed effort sequence: fast none -> retry low -> fast none -> multi-step low"
        )

        // Verify Request 2's outbound continuation image actually carried the red crosshair at (640, 360)
        let continuationJPEG = try XCTUnwrap(extractLastInputImageJPEG(from: bodies[1]))
        let decodedContinuation = try decodeRGBABytes(fromJPEG: continuationJPEG)
        let redPixels = countRedPixels(in: decodedContinuation, around: 640, centerY: 360, radius: 18)
        XCTAssertGreaterThan(redPixels, 20, "Continuation screenshot sent to Responses must contain the red crosshair marker")

        // Verify telemetry recorded all 4 `responses.usage` entries with matching efforts & reasoning_tokens
        let records = try readTelemetryRecords(from: eventsURL)
        let usageEvents = records.filter { ($0["name"] as? String) == "responses.usage" }
        XCTAssertEqual(usageEvents.count, 4)
        XCTAssertEqual(usageEvents.compactMap { $0["reasoning_effort"] as? String }, ["none", "low", "none", "low"])
        XCTAssertEqual(usageEvents.compactMap { $0["reasoning_tokens"] as? Int }, [0, 18, 0, 15])
    }
}
