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

        // DesktopSession.makeDefaultTransport returns ResponsesVoiceDirectTransport
        let transport = DesktopSession.makeDefaultTransport(
            config: apiKeyCfg,
            auth: AuthProvider(config: apiKeyCfg)
        )
        XCTAssertTrue(transport is ResponsesVoiceDirectTransport)

        // System prompt embeds canonical 31-command Skydive protocol without dynamic Tier-2 geometry
        let wirePrompt = ResponsesVoiceDirectTransport.makeSystemInstructions(config: apiKeyCfg)
        XCTAssertTrue(wirePrompt.contains("31-command desktop protocol"))
        XCTAssertFalse(wirePrompt.contains("Picture:"))
        XCTAssertTrue(wirePrompt.contains("hotkey spotlight"))

        // DesktopSession sets backendLabel to "Responses Direct (<model>)"
        let customModelCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "SKYDIVE_RESPONSES_MODEL": "gpt-4.1",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let state = AppState()
        _ = DesktopSession(state: state, config: customModelCfg, realtime: transport)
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
        await mockSTT.emit(.delta("你好"))
        await mockSTT.emit(.intermediateHypothesis("世界"))
        await mockSTT.emit(.speechStopped())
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
        if case .userTranscript(let text, let isFinal, _, _) = events[2] {
            XCTAssertEqual(text, "你好")
            XCTAssertFalse(isFinal)
        } else {
            XCTFail("Expected non-final delta, got \(events[2])")
        }
        if case .userTranscript(let text, let isFinal, _, _) = events[3] {
            XCTAssertEqual(text, "你好世界")
            XCTAssertFalse(isFinal)
        } else {
            XCTFail("Expected non-final hypothesis appended after confirmed prefix, got \(events[3])")
        }
        if case .speechStopped = events[4] {} else { XCTFail("Expected .speechStopped, got \(events[4])") }
        if case .userTranscript(let text, let isFinal, _, _) = events[5] {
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

    func testResponsesVoiceDirectTransportTwoBufferWireIntegrationAndResets() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false
        )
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
            transcriptionClient: sttClient,
            responsesClient: responses
        )

        struct TranscriptRecord: Equatable {
            let text: String
            let isFinal: Bool
        }
        let recordsBox = ThreadSafeBox<[TranscriptRecord]>([])
        let errorCountBox = ThreadSafeBox<Int>(0)
        let allReceivedExp = expectation(description: "All partial, completed, and failed events received")
        await composite.setEventHandler { event in
            switch event {
            case .userTranscript(let text, let isFinal, _, _):
                let count = recordsBox.withLock { list -> Int in
                    list.append(TranscriptRecord(text: text, isFinal: isFinal))
                    return list.count
                }
                if count == 12 && errorCountBox.get() == 1 {
                    allReceivedExp.fulfill()
                }
            case .error:
                let errCount = errorCountBox.withLock { c -> Int in
                    c += 1
                    return c
                }
                if recordsBox.get().count == 12 && errCount == 1 {
                    allReceivedExp.fulfill()
                }
            default:
                break
            }
        }

        try await composite.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated"}"#)

        // 1. Exact Voice Live v1 server-wire `intermediate` (NO `transcript` key) + `.completed` reset
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","intermediate":"打开日历"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"打开日历"}"#)

        // 2. delta("打开") + intermediate("日历") -> "打开日历", then intermediate("") -> "打开", then `.completed` reset
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"打开"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":"日历"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":""}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"打开"}"#)

        // 3. delta("open") + intermediate(" safari") -> intermediate(" settings") -> delta(" now"), then `.failed` reset
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_3","delta":"open"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_3","intermediate":" safari"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_3","intermediate":" settings"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_3","delta":" now"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_3","error":{"code":"transcription_failed","message":"boom"}}"#)

        // 4. Subsequent turn after `.failed` MUST start with a clean buffer (no leaked "open now"!)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_4","intermediate":"fresh"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_4","transcript":"fresh"}"#)

        await fulfillment(of: [allReceivedExp], timeout: 3.0)

        XCTAssertEqual(recordsBox.get(), [
            TranscriptRecord(text: "打开日历", isFinal: false),
            TranscriptRecord(text: "打开日历", isFinal: true),
            TranscriptRecord(text: "打开", isFinal: false),
            TranscriptRecord(text: "打开日历", isFinal: false),
            TranscriptRecord(text: "打开", isFinal: false),
            TranscriptRecord(text: "打开", isFinal: true),
            TranscriptRecord(text: "open", isFinal: false),
            TranscriptRecord(text: "open safari", isFinal: false),
            TranscriptRecord(text: "open settings", isFinal: false),
            TranscriptRecord(text: "open now", isFinal: false),
            TranscriptRecord(text: "fresh", isFinal: false),
            TranscriptRecord(text: "fresh", isFinal: true)
        ])

        let bufferAfterCompleted = await composite.currentPartialTranscriptBuffer()
        XCTAssertTrue(bufferAfterCompleted.isEmpty)

        // Verify resetConversation, stopVoiceTranscription, and disconnect all reset both buffers
        let resetExp1 = expectation(description: "Populated before resetConversation")
        let resetExp2 = expectation(description: "Populated before stopVoiceTranscription")
        let resetExp3 = expectation(description: "Populated before disconnect")
        await composite.setEventHandler { event in
            if case .userTranscript(let text, false, _, _) = event {
                if text == "a b" { resetExp1.fulfill() }
                if text == "c d" { resetExp2.fulfill() }
                if text == "e f" { resetExp3.fulfill() }
            }
        }

        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_r1","delta":"a"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_r1","intermediate":" b"}"#)
        await fulfillment(of: [resetExp1], timeout: 3.0)
        await composite.resetConversation(rotateCacheKey: false)
        let afterResetConv = await composite.currentPartialTranscriptBuffer()
        XCTAssertTrue(afterResetConv.isEmpty)

        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_r2","delta":"c"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_r2","intermediate":" d"}"#)
        await fulfillment(of: [resetExp2], timeout: 3.0)
        await composite.stopVoiceTranscription()
        let afterStopVoice = await composite.currentPartialTranscriptBuffer()
        XCTAssertTrue(afterStopVoice.isEmpty)

        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_r3","delta":"e"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_r3","intermediate":" f"}"#)
        await fulfillment(of: [resetExp3], timeout: 3.0)
        await composite.disconnect()
        let afterDisconnect = await composite.currentPartialTranscriptBuffer()
        XCTAssertTrue(afterDisconnect.isEmpty)
    }

    func testInterleavedUtteranceCompletedOrFailedNeverWipesActiveUtterancePartialBuffer() async throws {
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let sttClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .serverVAD(type: "server_vad", silenceDurationMs: 200)
            ),
            outboundSenderOverride: { _ in },
            turnPredictor: nil,
            useDefaultTurnPredictor: false,
            speechDetector: nil,
            useDefaultSpeechDetector: false
        )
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
            transcriptionClient: sttClient,
            responsesClient: responses
        )

        struct TranscriptRecord: Equatable {
            let text: String
            let isFinal: Bool
        }
        let recordsBox = ThreadSafeBox<[TranscriptRecord]>([])
        let errorCountBox = ThreadSafeBox<Int>(0)
        let doneExp = expectation(description: "Interleaved utterances A, B, and C delivered cleanly")
        await composite.setEventHandler { event in
            switch event {
            case .userTranscript(let text, let isFinal, _, _):
                let count = recordsBox.withLock { list -> Int in
                    list.append(TranscriptRecord(text: text, isFinal: isFinal))
                    return list.count
                }
                if count == 8 && errorCountBox.get() == 1 {
                    doneExp.fulfill()
                }
            case .error:
                let errCount = errorCountBox.withLock { c -> Int in
                    c += 1
                    return c
                }
                if recordsBox.get().count == 8 && errCount == 1 {
                    doneExp.fulfill()
                }
            default:
                break
            }
        }

        try await composite.connect()
        try await sttClient.connect()
        await sttClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"session.updated"}"#)

        // Utterance A speaks & commits, before its `.completed` arrives
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_A","delta":"first"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_A"}"#)

        // Utterance B starts speaking and receives delta("open")
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_B","delta":"open"}"#)

        // Late `.completed` for Utterance A arrives while B is active -> MUST NOT wipe B's confirmedPrefix!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_A","transcript":"First."}"#)

        // Utterance B receives intermediate(" Safari") -> combined MUST be "open Safari"!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_B","intermediate":" Safari"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_B"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_B","transcript":"Open Safari."}"#)

        // Also verify late `.failed` for Utterance B2 never wipes Utterance C's active partial buffer (even if C has stopped too)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_B2"}"#)

        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_C","delta":"打开"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_C"}"#)

        // Late `.failed` for item_B2 arrives while item_C is pending completion -> MUST preserve item_C's "打开"!
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_B2","error":{"code":"transcription_failed","message":"late fail"}}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_C","intermediate":"日历"}"#)
        await sttClient.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_C","transcript":"打开日历"}"#)

        await fulfillment(of: [doneExp], timeout: 3.0)

        XCTAssertEqual(recordsBox.get(), [
            TranscriptRecord(text: "first", isFinal: false),
            TranscriptRecord(text: "open", isFinal: false),
            TranscriptRecord(text: "First.", isFinal: true),
            TranscriptRecord(text: "open Safari", isFinal: false),
            TranscriptRecord(text: "Open Safari.", isFinal: true),
            TranscriptRecord(text: "打开", isFinal: false),
            TranscriptRecord(text: "打开日历", isFinal: false),
            TranscriptRecord(text: "打开日历", isFinal: true)
        ])
        let finalBuffer = await composite.currentPartialTranscriptBuffer()
        XCTAssertTrue(finalBuffer.isEmpty)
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

        let sseScript1 = try makeWireSSEScript(
            responseID: "resp_wire_1",
            deltas: ["move 640,", "360\n", "click\n", "正在点击\n"],
            inputTokens: 1200,
            cachedTokens: 900,
            outputTokens: 42,
            reasoningTokens: 0
        )
        let sseScript2 = try makeWireSSEScript(
            responseID: "resp_wire_2",
            deltas: ["好了\n"],
            inputTokens: 1350,
            cachedTokens: 1100,
            outputTokens: 12,
            reasoningTokens: 0
        )
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [sseScript1, sseScript2])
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
        let turnDoneExp = expectation(description: "Turn completes after wire click + prose")

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    let idx = captureCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if idx == 1 {
                        prewarmCapturedExp.fulfill()
                    }
                    return idx == 1 ? preFrame : postFrame
                },
                dockCheck: { _ in false },
                clickAction: { pt, _, _, _ in
                    clickedPoints.withLock { $0.append(pt) }
                },
                moveAction: { _ in },
                frontmostApp: { ("Safari", "com.apple.Safari", 4242) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                lumaChanged: { true },
                interruptCheck: { nil },
                ensureExternalFocus: { true },
                postActionSleep: { _ in }
            )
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
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(state.liveTranscript, "帮我点一下")
        XCTAssertEqual(clickedPoints.get().count, 0, "Intermediate hypothesis must never execute desktop actions")
        let preFinalRequestCount = await recorder.requestCount()
        XCTAssertEqual(preFinalRequestCount, 0, "Intermediate hypothesis must not call ResponsesClient")

        // 2. Speech stopped waits for final transcript (still 0 Responses HTTP calls)
        await mockSTT.emit(.speechStopped())
        try await Task.sleep(nanoseconds: 50_000_000)
        let afterStopRequestCount = await recorder.requestCount()
        XCTAssertEqual(afterStopRequestCount, 0, "speechStopped on responses-direct must wait for final transcript")

        // 3. Completed final transcript attaches fresh JPEG and runs full 32-command pipeline
        await mockSTT.emit(.completed(itemID: "item_click", transcript: "帮我点一下屏幕中间"))
        await fulfillment(of: [turnDoneExp], timeout: 5.0)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2, "Click must trigger continuation with post-click screenshot in turn 2")
        XCTAssertEqual(bodies[0]["model"] as? String, "gpt-4.1")
        XCTAssertNil(bodies[0]["tools"], ".wire mode must omit function_call tools")
        let reasoning0 = try XCTUnwrap(bodies[0]["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoning0["effort"] as? String, "none")
        XCTAssertNotNil(extractLastInputImageJPEG(from: bodies[0]), "Fresh screenshot must be attached to Responses request 1")
        XCTAssertNotNil(extractLastInputImageJPEG(from: bodies[1]), "Annotated post-click screenshot must be attached to Responses request 2")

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

        let clickEntry = try XCTUnwrap(executed.first(where: { $0.name == "click" }))
        XCTAssertTrue(clickEntry.ok)

        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[1]), postOriginalBytes, "Post-click outbound JPEG must stay raw without red crosshair re-encoding")
        XCTAssertEqual(postFrame.jpegData, postOriginalBytes, "Original CapturedFrame must stay unmutated")

        let records = try readTelemetryRecords(from: eventsURL)
        let responsesUsage = try XCTUnwrap(records.first(where: { ($0["name"] as? String) == "responses.usage" }))
        XCTAssertEqual(responsesUsage["model"] as? String, "gpt-4.1")
        XCTAssertEqual(responsesUsage["reasoning_effort"] as? String, "none")
        XCTAssertEqual(responsesUsage["input_tokens"] as? Int, 1200)
        XCTAssertEqual(responsesUsage["cached_tokens"] as? Int, 900)
        XCTAssertEqual(responsesUsage["output_tokens"] as? Int, 42)
        XCTAssertEqual(responsesUsage["reasoning_tokens"] as? Int, 0)
        XCTAssertNotNil(records.first(where: { ($0["name"] as? String) == "assistant.raw_wire" }))
        let toolCall = try XCTUnwrap(records.first(where: { ($0["name"] as? String) == "tool.call" && ($0["tool"] as? String) == "click" }))
        XCTAssertEqual(toolCall["raw_line"] as? String, "click")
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
                deltas: ["move 640,360\n", "click\n"],
                inputTokens: 1000,
                cachedTokens: 0,
                outputTokens: 12,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_2_retry",
                deltas: ["重试好了\n"],
                inputTokens: 1400,
                cachedTokens: 1000,
                outputTokens: 28,
                reasoningTokens: 18
            ),
            try makeWireSSEScript(
                responseID: "resp_3_fast",
                deltas: ["简单完成\n"],
                inputTokens: 1500,
                cachedTokens: 1300,
                outputTokens: 14,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_4_plan",
                deltas: ["计划完成\n"],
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

        let turn1Done = expectation(description: "Turn 1 (click no_effect -> retry continuation) completes")
        let turn2Done = expectation(description: "Turn 2 completes")
        let turn3Done = expectation(description: "Turn 3 completes")
        let completedTurnCount = ThreadSafeBox<Int>(0)

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in uniformFrame },
                dockCheck: { _ in false },
                clickAction: { _, _, _, _ in },
                moveAction: { _ in },
                frontmostApp: { ("Safari", "com.apple.Safari", 5001) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                lumaChanged: { false },
                interruptCheck: { nil },
                ensureExternalFocus: { true },
                postActionSleep: { _ in }
            )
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

        // Verify Request 2's outbound continuation image stayed raw and unannotated (#121: PointerMarkerAnnotator removed)
        let continuationJPEG = try XCTUnwrap(extractLastInputImageJPEG(from: bodies[1]))
        let decodedContinuation = try decodeRGBABytes(fromJPEG: continuationJPEG)
        let redPixels = countRedPixels(in: decodedContinuation, around: 640, centerY: 360, radius: 18)
        XCTAssertEqual(redPixels, 0, "Continuation screenshot sent to Responses must not contain a baked red crosshair marker")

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
                deltas: ["move 200,200\n", "click\n", "move 300,300\n", "click\n", "move 400,400\n", "click\n"],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 18,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_steered_2",
                deltas: ["好的，改点右下角\n"],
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
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { fresh in
                    captureFreshFlags.withLock { $0.append(fresh) }
                    return fresh ? freshPostInterruptFrame : initialFrame
                },
                dockCheck: { _ in false },
                clickAction: { pt, _, _, _ in
                    let count = clickedPoints.withLock { list -> Int in
                        list.append(pt)
                        return list.count
                    }
                    if count == 2 {
                        click2EnteredExp.fulfill()
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                },
                moveAction: { _ in },
                frontmostApp: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                lumaChanged: { true },
                interruptCheck: { nil },
                ensureExternalFocus: { true },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { _, _ in
            steeredTurnDoneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "v1", transcript: "给 Ethan 发条消息"))
        await fulfillment(of: [click2EnteredExp], timeout: 5.0)

        // Under v2.1 zero voice-side braking, mid-execution voice `.run` NEVER cancels queued commands
        // or in-flight SSE: Round 1 finishes cleanly and `drain()` seamlessly dispatches Round 2
        // preserving `previous_response_id` + fresh screenshot + updated user instruction!
        await mockSTT.emit(.completed(itemID: "v2_steer", transcript: "不对，点右下角"))
        await fulfillment(of: [steeredTurnDoneExp], timeout: 5.0)

        let clicks = clickedPoints.get()
        XCTAssertGreaterThanOrEqual(clicks.count, 2)
        XCTAssertTrue(
            captureFreshFlags.get().contains(true),
            "Drained continuation must capture a fresh post-round screenshot"
        )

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
        XCTAssertTrue(req2JSON.contains("不对，点右下角"))
        XCTAssertEqual(
            extractLastInputImageJPEG(from: bodies[1]),
            freshPostInterruptFrame.jpegData,
            "Steered request must attach the fresh post-interruption screenshot"
        )
        XCTAssertEqual(state.streamingAnswer, "好的，改点右下角")
    }

    // MARK: - 7. Canonical `sleep` Captures Fresh Screenshot & Persists Post-Sleep Frame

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
        let telemetry = TelemetryLogger(
            config: cfg,
            directory: tempDir,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: true
        )

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_wait_1",
                deltas: ["sleep50\n"],
                inputTokens: 800,
                cachedTokens: 0,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_wait_2",
                deltas: ["下拉列表已加载\n"],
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
        let doneExp = expectation(description: "Sleep continuation turn completes")

        let state = AppState()
        let gate = ActionGate()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            actionGate: gate,
            environment: DesktopEnvironment(
                captureFrame: { fresh in
                    let idx = captureCalls.withLock { calls -> Int in
                        let next = calls.count + 1
                        calls.append((next, fresh))
                        return next
                    }
                    return idx == 1 ? preWaitFrame : postWaitFrame
                },
                frontmostApp: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                ensureExternalFocus: { true },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "wait_turn", transcript: "等下拉列表出现"))
        await fulfillment(of: [doneExp], timeout: 5.0)
        telemetry.flush()

        let calls = captureCalls.get()
        XCTAssertGreaterThanOrEqual(calls.count, 2, "sleep must trigger a fresh screen capture before continuation")
        XCTAssertTrue(calls[1].fresh, "sleep continuation must capture fresh: true")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(
            extractLastInputImageJPEG(from: bodies[1]),
            postWaitFrame.jpegData,
            "Continuation after sleep must send the fresh post-sleep screenshot, NOT stale pre-sleep image"
        )

        let framesDir = try XCTUnwrap(telemetry.framesDirURL)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: framesDir.path)
        XCTAssertTrue(
            savedFiles.contains(where: { $0.contains("sleep") && $0.hasSuffix(".jpg") }),
            "TelemetryLogger must persist a post-sleep screenshot, found: \(savedFiles)"
        )
    }

    // MARK: - 8. Canonical `maxToolSteps` Default 40 & Hard Step Cap

    @MainActor
    func testWireMaxToolStepsDefault40StopsAtConfiguredLimit() async throws {
        XCTAssertEqual(DesktopSession.defaultMaxToolSteps, 40)

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_POINTER_MARKER": "0"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)

        let scripts: [[String]] = [
            try makeWireSSEScript(
                responseID: "resp_step_1",
                deltas: ["我正在查看本周三的会议。\n", "sleep10\n"],
                inputTokens: 800,
                cachedTokens: 0,
                outputTokens: 12,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_step_2",
                deltas: ["sleep10\n", "本周三有 2 场会议。\n"],
                inputTokens: 850,
                cachedTokens: 700,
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
        let doneExp = expectation(description: "Turn stops cleanly once maxToolSteps is reached")

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostApp: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                ensureExternalFocus: { true },
                postActionSleep: { _ in }
            ),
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
        XCTAssertEqual(bodies.count, 2, "Must stop cleanly after hitting maxToolSteps == 2")
        XCTAssertTrue(state.streamingAnswer.contains("本周三有 2 场会议"))
    }

    // MARK: - 9. Unified End-of-Batch Fresh Screenshot When Batch Has No Post-Action Image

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
                deltas: ["canvas.list\n"],
                inputTokens: 900,
                cachedTokens: 0,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_fresh_2",
                deltas: ["sleep10\n"],
                inputTokens: 950,
                cachedTokens: 700,
                outputTokens: 8,
                reasoningTokens: 0
            ),
            try makeWireSSEScript(
                responseID: "resp_fresh_3",
                deltas: ["已刷新画面并查看画布\n"],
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
        let doneExp = expectation(description: "canvas.list + sleep continuations complete with fresh screenshots")

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: composite,
            telemetry: telemetry,
            actionGate: ActionGate(),
            environment: DesktopEnvironment(
                captureFrame: { fresh in
                    let idx = captureCalls.withLock { calls -> Int in
                        let n = calls.count
                        calls.append((n, fresh))
                        return n
                    }
                    return frames[min(idx, frames.count - 1)]
                },
                frontmostApp: { ("Finder", "com.apple.finder", 100) },
                activeWindow: { _ in CGRect(x: 0, y: 0, width: 1280, height: 720) },
                postActionSleep: { _ in }
            )
        )
        session.onTurnCompleted = { _, _ in
            doneExp.fulfill()
        }

        await session.wireRealtimeEventsForTesting()
        try await composite.connect()

        await mockSTT.emit(.completed(itemID: "fresh_batch", transcript: "看看画布并刷新"))
        await fulfillment(of: [doneExp], timeout: 5.0)

        let calls = captureCalls.get()
        XCTAssertEqual(calls.count, 3, "Expected 3 captures (initial, continuation1, continuation2), got \(calls)")
        XCTAssertTrue(calls[1].fresh, "Continuation after canvas.list must capture fresh: true")
        XCTAssertTrue(calls[2].fresh, "Continuation after sleep must capture fresh: true")

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[0]), frame1.jpegData)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[1]), frame2.jpegData)
        XCTAssertEqual(extractLastInputImageJPEG(from: bodies[2]), frame3.jpegData)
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

        // 1. Prewarm HTTP/2 pool without ever touching voice STT.
        await composite.prewarmResponsesConnection()
        XCTAssertEqual(prewarmCalls.get(), 1)
        let sttConnectsAfterHTTPPrewarm = await mockSTT.connectCallCount
        XCTAssertEqual(sttConnectsAfterHTTPPrewarm, 0, "prewarmResponsesConnection() must not connect voice STT")

        // 2. connect() returns immediately without blocking pure-text turns, while eagerly pre-connecting
        //    voice STT in the background once so first PCM audio hits a warm socket with 0 duplicate connects.
        try await composite.connect()
        try await composite.sendUserText("打开备忘录", attachedJPEG: nil, triggerResponse: true)

        let requestCountAfterText = await recorder.requestCount()
        XCTAssertEqual(requestCountAfterText, 1)

        // Wait briefly for eager background voice prewarm triggered by connect() to finish before any PCM arrives.
        let deadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < deadline {
            if await composite.isVoiceTranscriptionConnected() { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sttConnectsBeforeAudio = await mockSTT.connectCallCount
        let isVoiceConnectedBeforeAudio = await composite.isVoiceTranscriptionConnected()
        XCTAssertEqual(sttConnectsBeforeAudio, 1, "connect() must eagerly pre-connect voice STT once in background")
        XCTAssertTrue(isVoiceConnectedBeforeAudio, "Voice STT must be ready BEFORE first PCM audio arrives")

        // 3. First audio PCM chunks reuse the warm pre-connected socket in FIFO order without reconnecting.
        let c1 = Data([0x01, 0x02])
        let c2 = Data([0x03, 0x04])
        await composite.appendAudioPCM16(c1)
        await composite.appendAudioPCM16(c2)

        let sttConnectsAfterVoice = await mockSTT.connectCallCount
        let receivedChunks = await mockSTT.receivedAudioChunks
        let isVoiceConnectedAfterAudio = await composite.isVoiceTranscriptionConnected()
        XCTAssertEqual(sttConnectsAfterVoice, 1, "Eagerly prewarmed voice socket must NOT reconnect on first audio")
        XCTAssertTrue(isVoiceConnectedAfterAudio)
        XCTAssertEqual(receivedChunks, [c1, c2])
    }

    func testEagerPrewarmVoiceConnectionIsNonBlockingResilientAndWakesDormantClient() async throws {
        actor FailingOrGatedSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
            private(set) var isConnected = false
            private(set) var connectCalls = 0
            private(set) var disconnectCalls = 0
            private(set) var wakeCalls = 0
            private var shouldFailConnect = false
            private var holdConnect = false
            private var connectEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var connectReleaseContinuation: CheckedContinuation<Void, Never>?

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                eventHandler = handler
            }

            func configure(shouldFail: Bool = false, holdConnect: Bool = false) {
                self.shouldFailConnect = shouldFail
                self.holdConnect = holdConnect
            }

            func waitForConnectEntry() async {
                if connectReleaseContinuation != nil || connectCalls > 0 { return }
                await withCheckedContinuation { cont in
                    connectEnteredWaiters.append(cont)
                }
            }

            func releaseHeldConnect() {
                let cont = connectReleaseContinuation
                connectReleaseContinuation = nil
                cont?.resume()
            }

            func connect() async throws {
                connectCalls += 1
                if holdConnect {
                    holdConnect = false
                    await withCheckedContinuation { cont in
                        connectReleaseContinuation = cont
                        let waiters = connectEnteredWaiters
                        connectEnteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                }
                if shouldFailConnect {
                    throw AzureTranscriptionError.handshakeTimeout
                }
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"))
            }

            func disconnect() async {
                disconnectCalls += 1
                isConnected = false
            }

            func connected() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
            @discardableResult
            func wakeIfDormant() async -> Bool {
                wakeCalls += 1
                return true
            }
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])

        // Case 1: Unreachable ASR during connect() NEVER fails connect() or blocks pure-text turns.
        let failingSTT = FailingOrGatedSTT()
        await failingSTT.configure(shouldFail: true)
        let sseScript = try makeWireSSEScript(
            responseID: "resp_resilient_text",
            deltas: ["say ok\n", "done\n"],
            inputTokens: 400,
            cachedTokens: 0,
            outputTokens: 6,
            reasoningTokens: 0
        )
        let recorder = ScriptedResponsesRequestRecorder(sseScripts: [sseScript])
        let responses1 = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            reasoningEffort: .none,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.handle(req) }
        )
        let resilientTransport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: failingSTT,
            responsesClient: responses1
        )
        let receivedEvents = ThreadSafeBox<[RealtimeEvent]>([])
        await resilientTransport.setEventHandler { ev in
            receivedEvents.withLock { $0.append(ev) }
        }

        try await resilientTransport.connect()
        try await resilientTransport.sendUserText("纯文本测试", attachedJPEG: nil, triggerResponse: true)
        try await Task.sleep(nanoseconds: 50_000_000)

        let stillConnected = await resilientTransport.connected()
        let voiceConnectedAfterFail = await resilientTransport.isVoiceTranscriptionConnected()
        let reqCount = await recorder.requestCount()
        XCTAssertTrue(stillConnected, "Failed background ASR prewarm must NOT tear down Responses transport")
        XCTAssertFalse(voiceConnectedAfterFail)
        XCTAssertEqual(reqCount, 1)
        XCTAssertFalse(receivedEvents.get().contains {
            if case .disconnected = $0 { return true }
            if case .error = $0 { return true }
            return false
        }, "Failed background ASR prewarm must not surface .error or .disconnected to text startup")

        // Case 2: prewarmVoiceConnection() on a real dormant AzureTranscriptionClient wakes it back to .ready.
        let realSTT = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0
            ),
            outboundSenderOverride: { _ in }
        )
        let responses2 = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let wakeTransport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: realSTT,
            responsesClient: responses2
        )

        // Calling prewarmVoiceConnection() directly before connect() eagerly initiates handshake.
        await wakeTransport.prewarmVoiceConnection()
        await wakeTransport.prewarmVoiceConnection() // idempotent
        let deadline1 = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < deadline1 {
            if await realSTT.currentHandshakeState() == .awaitingSessionCreated { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let handshakingState = await realSTT.currentHandshakeState()
        XCTAssertEqual(handshakingState, .awaitingSessionCreated)

        await realSTT.handleServerEventJSON(#"{"type":"session.created","session":{"id":"pw_1"}}"#)
        await realSTT.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"pw_1"}}"#)
        let deadline2 = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < deadline2 {
            if await wakeTransport.isVoiceTranscriptionConnected() { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let voiceReadyBeforeAudio = await wakeTransport.isVoiceTranscriptionConnected()
        XCTAssertTrue(voiceReadyBeforeAudio)

        // Put realSTT into `.dormant` -> prewarmVoiceConnection() / handleSystemDidWake() wakes it proactively!
        await realSTT.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle"}}"#)
        let isDormant = await realSTT.currentHandshakeState()
        XCTAssertEqual(isDormant, .dormant)

        await wakeTransport.prewarmVoiceConnection()
        let deadline3 = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < deadline3 {
            if await realSTT.currentHandshakeState() == .awaitingSessionCreated { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let wakingFromDormant = await realSTT.currentHandshakeState()
        XCTAssertEqual(wakingFromDormant, .awaitingSessionCreated, "prewarmVoiceConnection() must wake a .dormant client")

        await realSTT.handleServerEventJSON(#"{"type":"session.created","session":{"id":"pw_2"}}"#)
        await realSTT.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"pw_2"}}"#)
        let readyAfterWake = await realSTT.currentHandshakeState()
        XCTAssertEqual(readyAfterWake, .ready)
        await wakeTransport.disconnect()
    }

    func testStopVoiceTranscriptionCancelsInFlightEagerPrewarmWithoutLeakingOpenSocket() async throws {
        actor SlowConnectMockSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
            private(set) var isConnected = false
            private(set) var connectCount = 0
            private(set) var disconnectCount = 0
            private var holdFirstConnect = true
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                eventHandler = handler
            }

            func waitForFirstConnectEntry() async {
                if releaseContinuation != nil { return }
                await withCheckedContinuation { cont in
                    enteredWaiters.append(cont)
                }
            }

            func releaseFirstConnect() {
                let cont = releaseContinuation
                releaseContinuation = nil
                cont?.resume()
            }

            func connect() async throws {
                connectCount += 1
                if holdFirstConnect {
                    holdFirstConnect = false
                    await withCheckedContinuation { cont in
                        releaseContinuation = cont
                        let waiters = enteredWaiters
                        enteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                }
                // Simulate a socket that completes opening even after the caller was cancelled.
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"))
            }

            func disconnect() async {
                disconnectCount += 1
                isConnected = false
            }

            func connected() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let slowSTT = SlowConnectMockSTT()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: slowSTT,
            responsesClient: responses
        )

        // 1. connect() returns immediately while eager prewarm is suspended inside slowSTT.connect().
        try await transport.connect()
        await slowSTT.waitForFirstConnectEntry()

        // 2. stopVoiceTranscription() runs while the eager prewarm handshake is still in flight.
        await transport.stopVoiceTranscription()

        // 3. The stale prewarm handshake finally finishes opening a socket AFTER stopVoiceTranscription() returned.
        await slowSTT.releaseFirstConnect()

        // Wait for stale-epoch cleanup to close the late-opened socket.
        let deadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < deadline {
            let disconnects = await slowSTT.disconnectCount
            let isOpen = await slowSTT.connected()
            if disconnects >= 2 && !isOpen { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let leakedSocketOpen = await slowSTT.connected()
        let voiceFlag = await transport.isVoiceTranscriptionConnected()
        let disconnectCount = await slowSTT.disconnectCount
        XCTAssertFalse(leakedSocketOpen, "Cancelled eager prewarm MUST NOT leak an open transcription socket")
        XCTAssertFalse(voiceFlag, "isVoiceTranscriptionConnected must remain false after cancelled prewarm completes")
        XCTAssertGreaterThanOrEqual(disconnectCount, 2, "Late-completing stale prewarm must disconnect its socket")

        // 4. Subsequent prewarmVoiceConnection() / prewarmIfIdle() while explicitly stopped must stay a no-op.
        await transport.prewarmVoiceConnection()
        await transport.prewarmIfIdle()
        try await Task.sleep(nanoseconds: 40_000_000)
        let connectsWhileStopped = await slowSTT.connectCount
        let connectedWhileStopped = await slowSTT.connected()
        XCTAssertEqual(connectsWhileStopped, 1, "Explicitly stopped voice must not be prewarmed until restarted")
        XCTAssertFalse(connectedWhileStopped)

        // 5. Explicit voice restart via PCM audio reconnects cleanly.
        await transport.appendAudioPCM16(Data([0x01, 0x02]))
        let connectsAfterRestart = await slowSTT.connectCount
        let connectedAfterRestart = await slowSTT.connected()
        let voiceFlagAfterRestart = await transport.isVoiceTranscriptionConnected()
        XCTAssertEqual(connectsAfterRestart, 2)
        XCTAssertTrue(connectedAfterRestart)
        XCTAssertTrue(voiceFlagAfterRestart)
    }

    func testStaleBackgroundPrewarmNeverDisconnectsRestartedForegroundVoiceOrOverwritesPrewarmOnlyFlag() async throws {
        // Part A (Bug A): Stale cancelled prewarm finishing AFTER foreground voice restarted must NEVER
        // disconnect the newer foreground connection generation.
        actor VersionedRaceMockSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
            private(set) var isConnected = false
            private(set) var generation: UInt64 = 0
            private(set) var disconnectCalls: [(expectedGen: UInt64?, applied: Bool)] = []
            private(set) var receivedAudio: [Data] = []
            private var holdConnectNumber: Int? = 1
            private var failHeldConnect = false
            private var heldConnectEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var heldConnectRelease: CheckedContinuation<Void, Never>?

            func configure(holdConnectNumber: Int?, failHeldConnect: Bool = false) {
                self.holdConnectNumber = holdConnectNumber
                self.failHeldConnect = failHeldConnect
            }

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                self.eventHandler = { event, _ in handler(event) }
            }

            func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
                self.eventHandler = handler
            }

            func waitForHeldConnectEntry() async {
                if heldConnectRelease != nil { return }
                await withCheckedContinuation { cont in
                    heldConnectEnteredWaiters.append(cont)
                }
            }

            func releaseHeldConnect() {
                let cont = heldConnectRelease
                heldConnectRelease = nil
                cont?.resume()
            }

            func connect() async throws {
                generation &+= 1
                let myGen = generation
                if holdConnectNumber == Int(myGen) {
                    holdConnectNumber = nil
                    await withCheckedContinuation { cont in
                        heldConnectRelease = cont
                        let waiters = heldConnectEnteredWaiters
                        heldConnectEnteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                    if failHeldConnect {
                        throw AzureTranscriptionError.handshakeTimeout
                    }
                }
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"), nil)
            }

            func disconnect() async {
                disconnectCalls.append((nil, true))
                isConnected = false
            }

            func currentConnectionGeneration() async -> UInt64 {
                generation
            }

            func disconnectIfGeneration(_ expectedGeneration: UInt64) async {
                let matches = (generation == expectedGeneration)
                disconnectCalls.append((expectedGeneration, matches))
                if matches {
                    isConnected = false
                }
            }

            func connected() async -> Bool { isConnected }
            func hasActiveOrPendingConnection() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async { receivedAudio.append(pcmData) }
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let mockA = VersionedRaceMockSTT()
        let responsesA = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transportA = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockA,
            responsesClient: responsesA
        )

        // 1. connect() launches background prewarm (gen 1) which suspends in mockA.connect().
        try await transportA.connect()
        await mockA.waitForHeldConnectEntry()

        // 2. stopVoiceTranscription() advances epoch, then foreground audio immediately restarts voice (gen 2).
        await transportA.stopVoiceTranscription()
        let audioAfterRestart = Data([0x10, 0x20, 0x30, 0x40])
        await transportA.appendAudioPCM16(audioAfterRestart)

        let genAfterRestart = await mockA.currentConnectionGeneration()
        XCTAssertEqual(genAfterRestart, 2)

        // 3. Stale gen 1 prewarm finally returns AFTER gen 2 is active -> MUST NOT disconnect gen 2!
        await mockA.releaseHeldConnect()
        try await Task.sleep(nanoseconds: 40_000_000)

        let genStillOpen = await mockA.connected()
        let voiceFlagStillTrue = await transportA.isVoiceTranscriptionConnected()
        let receivedA = await mockA.receivedAudio
        let finalGen = await mockA.currentConnectionGeneration()
        XCTAssertEqual(finalGen, 2)
        XCTAssertTrue(genStillOpen, "Stale gen 1 prewarm MUST NEVER disconnect restarted foreground gen 2")
        XCTAssertTrue(voiceFlagStillTrue)
        XCTAssertEqual(receivedA, [audioAfterRestart])
        await transportA.disconnect()

        // Also test the `catch` branch of Bug A: stale gen 1 prewarm throws AFTER foreground gen 2 restarted!
        let mockAFail = VersionedRaceMockSTT()
        await mockAFail.configure(holdConnectNumber: 1, failHeldConnect: true)
        let responsesAFail = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transportAFail = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockAFail,
            responsesClient: responsesAFail
        )
        try await transportAFail.connect()
        await mockAFail.waitForHeldConnectEntry()
        await transportAFail.stopVoiceTranscription()
        await transportAFail.appendAudioPCM16(audioAfterRestart)
        await mockAFail.releaseHeldConnect()
        try await Task.sleep(nanoseconds: 40_000_000)

        let failBranchGen = await mockAFail.currentConnectionGeneration()
        let failBranchStillOpen = await mockAFail.connected()
        let failBranchVoiceFlag = await transportAFail.isVoiceTranscriptionConnected()
        XCTAssertEqual(failBranchGen, 2)
        XCTAssertTrue(failBranchStillOpen, "Failing stale gen 1 prewarm catch-branch MUST NEVER disconnect restarted gen 2")
        XCTAssertTrue(failBranchVoiceFlag)
        await transportAFail.disconnect()

        // Part B (Bug B): Background prewarm suspended in `ensureChildHandlersWired()` MUST NOT overwrite
        // `isVoicePrewarmOnly = true` after foreground `appendAudioPCM16` joins, so real active disconnects surface.
        actor HandlerGateMockSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
            private(set) var isConnected = false
            private(set) var connectCount = 0
            private(set) var disconnectCount = 0
            private(set) var receivedAudio: [Data] = []
            private var holdHandlerSetup = true
            private var setupEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var setupRelease: CheckedContinuation<Void, Never>?

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                await setContextualEventHandler { event, _ in handler(event) }
            }

            func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
                self.eventHandler = handler
                if holdHandlerSetup {
                    holdHandlerSetup = false
                    await withCheckedContinuation { cont in
                        setupRelease = cont
                        let waiters = setupEnteredWaiters
                        setupEnteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                }
            }

            func waitForHandlerSetupEntry() async {
                if setupRelease != nil { return }
                await withCheckedContinuation { cont in
                    setupEnteredWaiters.append(cont)
                }
            }

            func releaseHandlerSetup() {
                let cont = setupRelease
                setupRelease = nil
                cont?.resume()
            }

            func connect() async throws {
                connectCount += 1
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"), nil)
            }

            func disconnect() async {
                disconnectCount += 1
                isConnected = false
            }

            func simulateUnexpectedActiveDrop() {
                isConnected = false
                eventHandler?(.disconnected(reason: "active_voice_socket_eof"), nil)
            }

            func connected() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async { receivedAudio.append(pcmData) }
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
        }

        let mockB = HandlerGateMockSTT()
        let responsesB = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transportB = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockB,
            responsesClient: responsesB
        )
        let eventsB = ThreadSafeBox<[RealtimeEvent]>([])

        // 1. Kick off background prewarm BEFORE wiring handlers so it suspends inside ensureChildHandlersWired().
        await transportB.prewarmVoiceConnection()
        await mockB.waitForHandlerSetupEntry()

        // 2. While background prewarm is suspended in ensureChildHandlersWired(), foreground audio arrives!
        let fgChunk = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let fgAudioTask = Task {
            await transportB.appendAudioPCM16(fgChunk)
        }
        try await Task.sleep(nanoseconds: 25_000_000)

        // 3. Release handler setup gate -> both background prewarm and foreground audio proceed.
        await mockB.releaseHandlerSetup()
        await fgAudioTask.value
        try await transportB.connect()
        await transportB.setEventHandler { ev in
            eventsB.withLock { $0.append(ev) }
        }

        let receivedB = await mockB.receivedAudio
        let connectsB = await mockB.connectCount
        XCTAssertEqual(receivedB, [fgChunk])
        XCTAssertEqual(connectsB, 1)

        // 4. Now simulate an unexpected drop on the active foreground voice connection:
        //    because foreground voice joined, `isVoicePrewarmOnly` MUST be false and `.disconnected` MUST surface!
        await mockB.simulateUnexpectedActiveDrop()
        let dropDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < dropDeadline {
            if eventsB.get().contains(where: { if case .disconnected = $0 { return true }; return false }) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let sawDisconnect = eventsB.get().contains {
            if case .disconnected(let reason) = $0 {
                return reason.contains("active_voice_socket_eof")
            }
            return false
        }
        XCTAssertTrue(sawDisconnect, "Background prewarm must NOT overwrite isVoicePrewarmOnly=true after foreground voice joined")

        // Part C (Codex addendum): stopVoiceTranscription() suspended across `discardAllUnpromotedSpeculativeResponses()`
        // MUST NOT disconnect a newer voice connection started while stopVoiceTranscription() was suspended!
        let mockC = VersionedRaceMockSTT()
        await mockC.configure(holdConnectNumber: nil)
        let responsesC = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transportC = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockC,
            responsesClient: responsesC
        )
        try await transportC.connect()
        await transportC.appendAudioPCM16(Data([0x01, 0x02]))
        let genBeforeStop = await mockC.currentConnectionGeneration()
        XCTAssertEqual(genBeforeStop, 1)

        // Fire stopVoiceTranscription() and IMMEDIATELY restart voice via appendAudioPCM16() so restart
        // races with stopVoiceTranscription()'s suspension in discardAllUnpromotedSpeculativeResponses().
        let stopTask = Task { await transportC.stopVoiceTranscription() }
        await Task.yield()
        let postStopChunk = Data([0x09, 0x0A])
        await transportC.appendAudioPCM16(postStopChunk)
        await stopTask.value

        let stillConnectedAfterRace = await mockC.connected()
        let voiceFlagAfterRace = await transportC.isVoiceTranscriptionConnected()
        XCTAssertTrue(stillConnectedAfterRace, "Older stopVoiceTranscription() must NOT disconnect a newer restarted voice connection")
        XCTAssertTrue(voiceFlagAfterRace)
        await transportC.disconnect()

        // Part D (Codex Round-2 Delta): Foreground connectVoiceIfNeeded() suspended in `ensureChildHandlersWired()`
        // when `stopVoiceTranscription()` runs MUST NOT resurrect the stopped connection upon resuming, and
        // `stopVoiceTranscription()` must still disconnect cleanly (not blocked by stale foreground count).
        let mockD = HandlerGateMockSTT()
        let responsesD = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transportD = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockD,
            responsesClient: responsesD
        )

        let staleForegroundConnect = Task {
            try await transportD.connectVoiceIfNeeded()
        }
        await mockD.waitForHandlerSetupEntry()

        // Stop voice while foreground connectVoiceIfNeeded() is suspended in ensureChildHandlersWired().
        await transportD.stopVoiceTranscription()

        // Release handler setup gate -> stale foreground connect MUST observe epoch mismatch and exit cleanly.
        await mockD.releaseHandlerSetup()
        try await staleForegroundConnect.value

        let connectsD = await mockD.connectCount
        let disconnectsD = await mockD.disconnectCount
        let connectedD = await mockD.connected()
        let voiceFlagD = await transportD.isVoiceTranscriptionConnected()
        XCTAssertEqual(connectsD, 0, "Stale foreground connectVoiceIfNeeded() suspended before stop must NOT call client.connect()")
        XCTAssertEqual(disconnectsD, 1, "stopVoiceTranscription() must still invoke disconnect() even if a pre-stop foreground connect was suspended")
        XCTAssertFalse(connectedD, "Voice socket must remain disconnected after concurrent stop")
        XCTAssertFalse(voiceFlagD, "isVoiceTranscriptionConnected must remain false after concurrent stop")
    }

    func testResumeVoiceConnectionAfterStopAndDormancyPreservesPrivacyAndStartsBeforeFirstPCM() async throws {
        actor TriggerTrackingSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
            private(set) var isConnected = false
            private(set) var connectTriggers: [String] = []
            private(set) var wakeTriggers: [String] = []
            private(set) var disconnectCount = 0
            private(set) var receivedAudio: [Data] = []
            private(set) var generation: UInt64 = 0

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                self.eventHandler = { event, _ in handler(event) }
            }

            func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
                self.eventHandler = handler
            }

            func connect() async throws {
                try await connect(trigger: "connect")
            }

            func connect(trigger: String) async throws {
                generation &+= 1
                connectTriggers.append(trigger)
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"), nil)
            }

            func disconnect() async {
                disconnectCount += 1
                isConnected = false
            }

            func connected() async -> Bool { isConnected }
            func hasActiveOrPendingConnection() async -> Bool { isConnected }
            func currentConnectionGeneration() async -> UInt64 { generation }
            func appendAudioPCM16(_ pcmData: Data) async { receivedAudio.append(pcmData) }
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}

            @discardableResult
            func wakeIfDormant() async -> Bool {
                await wakeIfDormant(trigger: "proactive_wake")
            }

            @discardableResult
            func wakeIfDormant(trigger: String) async -> Bool {
                wakeTriggers.append(trigger)
                return true
            }
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])

        // 1. Explicit stopVoiceTranscription() blocks background prewarm, handleSystemDidWake(), and connect().
        let mockSTT = TriggerTrackingSTT()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        try await transport.connect()
        // Wait briefly for initial connect() background prewarm to run.
        let initialPrewarmDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < initialPrewarmDeadline {
            if await mockSTT.connectTriggers.count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialTriggers = await mockSTT.connectTriggers
        XCTAssertEqual(initialTriggers, ["prewarm"])

        await transport.stopVoiceTranscription()
        let connectedAfterStop = await mockSTT.connected()
        XCTAssertFalse(connectedAfterStop)

        // Privacy negative controls: background prewarm, idle prewarm, macOS wake, and text-transport connect()
        // MUST all stay blocked while voiceExplicitlyStopped == true.
        await transport.prewarmVoiceConnection()
        await transport.prewarmIfIdle()
        await transport.handleSystemDidWake()
        try await transport.connect()
        try await Task.sleep(nanoseconds: 40_000_000)

        let triggersWhileStopped = await mockSTT.connectTriggers
        let stillDisconnectedWhileStopped = await mockSTT.connected()
        let voiceFlagWhileStopped = await transport.isVoiceTranscriptionConnected()
        XCTAssertEqual(triggersWhileStopped, ["prewarm"], "Background prewarm, wake, and connect() must NOT reconnect stopped voice")
        XCTAssertFalse(stillDisconnectedWhileStopped)
        XCTAssertFalse(voiceFlagWhileStopped)

        // 2. Explicit resumeVoiceConnection() clears voiceExplicitlyStopped and connects BEFORE any appendAudioPCM16 call.
        await transport.resumeVoiceConnection()
        let triggersAfterResume = await mockSTT.connectTriggers
        let connectedAfterResume = await mockSTT.connected()
        let voiceFlagAfterResume = await transport.isVoiceTranscriptionConnected()
        let audioBeforePCM = await mockSTT.receivedAudio
        XCTAssertEqual(triggersAfterResume, ["prewarm", "voice_resume"])
        XCTAssertTrue(connectedAfterResume)
        XCTAssertTrue(voiceFlagAfterResume)
        XCTAssertTrue(audioBeforePCM.isEmpty, "ASR connect must happen before any PCM audio arrives")

        // Subsequent first PCM chunk reuses the already-resumed connection without duplicate connect calls.
        let firstChunk = Data([0x11, 0x22, 0x33, 0x44])
        await transport.appendAudioPCM16(firstChunk)
        let triggersAfterFirstPCM = await mockSTT.connectTriggers
        let audioAfterFirstPCM = await mockSTT.receivedAudio
        XCTAssertEqual(triggersAfterFirstPCM, ["prewarm", "voice_resume"])
        XCTAssertEqual(audioAfterFirstPCM, [firstChunk])
        await transport.disconnect()

        // 3. Real AzureTranscriptionClient: resumeVoiceConnection() when connected + .dormant immediately wakes
        //    with connect_trigger="voice_resume" before first PCM, and emits exactly one transcription.connected event.
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-resume-dormant-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let realSTT = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0
            ),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        let responsesDormant = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let dormantTransport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: telemetry,
            transcriptionClient: realSTT,
            responsesClient: responsesDormant
        )
        await dormantTransport.setEventHandler { _ in }

        await dormantTransport.resumeVoiceConnection()
        let initialHandshakeState = await realSTT.currentHandshakeState()
        XCTAssertEqual(initialHandshakeState, .awaitingSessionCreated)
        await realSTT.handleServerEventJSON(#"{"type":"session.created","session":{"id":"res_1"}}"#)
        await realSTT.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"res_1"}}"#)
        let readyState = await realSTT.currentHandshakeState()
        XCTAssertEqual(readyState, .ready)

        // Enter .dormant silently, then call resumeVoiceConnection() BEFORE sending any PCM.
        await realSTT.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle"}}"#)
        let dormantState = await realSTT.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)

        await dormantTransport.resumeVoiceConnection()
        let wakingState = await realSTT.currentHandshakeState()
        XCTAssertEqual(wakingState, .awaitingSessionCreated, "resumeVoiceConnection() must wake a .dormant socket before first PCM")

        await realSTT.handleServerEventJSON(#"{"type":"session.created","session":{"id":"res_2"}}"#)
        await realSTT.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"res_2"}}"#)
        let readyAfterDormantWake = await realSTT.currentHandshakeState()
        XCTAssertEqual(readyAfterDormantWake, .ready)

        // Allow childEventPumpTask to process both bridged `.connected` events before flushing telemetry.
        try await Task.sleep(nanoseconds: 40_000_000)
        telemetry.flush()

        let rawLog = try String(contentsOf: eventsURL, encoding: .utf8)
        let connectedRecords: [[String: Any]] = rawLog
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["name"] as? String) == "transcription.connected" else { return nil }
                return obj
            }
        XCTAssertEqual(connectedRecords.count, 2, "Must emit exactly one transcription.connected per handshake (no duplicate from transport)")
        XCTAssertEqual(connectedRecords[0]["connect_trigger"] as? String, "voice_resume")
        XCTAssertEqual(connectedRecords[1]["connect_trigger"] as? String, "voice_resume")
        XCTAssertEqual(connectedRecords[1]["buffered_pcm_ms"] as? Double, 0.0)
        XCTAssertEqual(connectedRecords[1]["connection_generation"] as? Int, 2)
        await dormantTransport.disconnect()
    }

    @MainActor
    func testDesktopSessionStartVoiceSessionEagerlyResumesASRAfterExplicitStopBeforeFirstPCM() async throws {
        actor SessionResumeMockSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
            private(set) var isConnected = false
            private(set) var connectTriggers: [String] = []
            private(set) var disconnectCount = 0

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                self.eventHandler = { event, _ in handler(event) }
            }

            func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
                self.eventHandler = handler
            }

            func connect() async throws {
                try await connect(trigger: "connect")
            }

            func connect(trigger: String) async throws {
                connectTriggers.append(trigger)
                isConnected = true
                eventHandler?(.connected(model: "azure-streaming-asr"), nil)
            }

            func disconnect() async {
                disconnectCount += 1
                isConnected = false
            }

            func connected() async -> Bool { isConnected }
            func hasActiveOrPendingConnection() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let mockSTT = SessionResumeMockSTT()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            environment: DesktopEnvironment(
                micPermission: { true },
                audioStart: {}
            )
        )
        defer { session.stopAll(triggerConsolidation: false, playCue: false) }

        // 1. Start and explicitly stop voice session -> sets voiceExplicitlyStopped = true.
        session.startVoiceSession()
        let firstConnectDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < firstConnectDeadline {
            let count = await mockSTT.connectTriggers.count
            if state.isVoiceActive && count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstConnectCount = await mockSTT.connectTriggers.count
        XCTAssertEqual(firstConnectCount, 1)

        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        let stopDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < stopDeadline {
            let stillOpen = await mockSTT.connected()
            let disconnects = await mockSTT.disconnectCount
            if !stillOpen && disconnects >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let connectedAfterStop = await mockSTT.connected()
        XCTAssertFalse(connectedAfterStop)

        // 2. Restart voice session WITHOUT feeding any PCM chunk -> startVoiceSession() must eagerly resume ASR!
        session.startVoiceSession()
        let resumeDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < resumeDeadline {
            let count = await mockSTT.connectTriggers.count
            if state.isVoiceActive && count >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let triggersAfterRestart = await mockSTT.connectTriggers
        let connectedAfterRestart = await mockSTT.connected()
        XCTAssertEqual(triggersAfterRestart.last, "voice_resume", "startVoiceSession() must eagerly invoke resumeVoiceConnection() before first PCM arrives")
        XCTAssertTrue(connectedAfterRestart)
    }

    @MainActor
    func testDesktopSessionVoiceLifecycleSerializesRapidStartStopAndStopStartWithoutResurrection() async throws {
        actor SerializedLifecycleMockSTT: AzureTranscriptionTransport {
            private var eventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
            private(set) var isConnected = false
            private(set) var operations: [String] = []

            private var holdNextConnect = false
            private var connectEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var connectRelease: CheckedContinuation<Void, Never>?

            private var holdNextDisconnect = false
            private var disconnectEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var disconnectRelease: CheckedContinuation<Void, Never>?

            func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
                self.eventHandler = { event, _ in handler(event) }
            }

            func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
                self.eventHandler = handler
            }

            func armConnectHold() { holdNextConnect = true }
            func waitForConnectEntry() async {
                if connectRelease != nil { return }
                await withCheckedContinuation { connectEnteredWaiters.append($0) }
            }
            func releaseHeldConnect() {
                let cont = connectRelease
                connectRelease = nil
                cont?.resume()
            }

            func armDisconnectHold() { holdNextDisconnect = true }
            func waitForDisconnectEntry() async {
                if disconnectRelease != nil { return }
                await withCheckedContinuation { disconnectEnteredWaiters.append($0) }
            }
            func releaseHeldDisconnect() {
                let cont = disconnectRelease
                disconnectRelease = nil
                cont?.resume()
            }

            func connect() async throws {
                try await connect(trigger: "connect")
            }

            func connect(trigger: String) async throws {
                operations.append("connect_enter:\(trigger)")
                if holdNextConnect {
                    holdNextConnect = false
                    await withCheckedContinuation { cont in
                        connectRelease = cont
                        let waiters = connectEnteredWaiters
                        connectEnteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                }
                isConnected = true
                operations.append("connect_done:\(trigger)")
                eventHandler?(.connected(model: "azure-streaming-asr"), nil)
            }

            func disconnect() async {
                operations.append("disconnect_enter")
                if holdNextDisconnect {
                    holdNextDisconnect = false
                    await withCheckedContinuation { cont in
                        disconnectRelease = cont
                        let waiters = disconnectEnteredWaiters
                        disconnectEnteredWaiters.removeAll()
                        waiters.forEach { $0.resume() }
                    }
                }
                isConnected = false
                operations.append("disconnect_done")
            }

            func connected() async -> Bool { isConnected }
            func hasActiveOrPendingConnection() async -> Bool { isConnected }
            func appendAudioPCM16(_ pcmData: Data) async {}
            func commitAudioBuffer() async throws {}
            func clearAudioBuffer() async throws {}
        }

        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo-responses.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let mockSTT = SerializedLifecycleMockSTT()
        let responses = ResponsesClient(
            config: cfg,
            model: cfg.responsesModel,
            instructions: "STATIC",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            environment: DesktopEnvironment(
                micPermission: { true },
                audioStart: {}
            )
        )
        defer { session.stopAll(triggerConsolidation: false, playCue: false) }

        // Establish initial voice session then explicitly stop so subsequent resume takes the foreground path.
        session.startVoiceSession()
        let initDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < initDeadline {
            let open = await mockSTT.connected()
            if state.isVoiceActive && open { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        let initStopDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < initStopDeadline {
            let open = await mockSTT.connected()
            if !state.isVoiceActive && !open { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Case 1: Rapid Start -> Stop while resumeVoiceConnection() is in flight inside connect(trigger: "voice_resume").
        // Unified voiceConnectionLifecycleTask must serialize stop AFTER resume finishes so socket NEVER resurrects!
        await mockSTT.armConnectHold()
        session.startVoiceSession()
        await mockSTT.waitForConnectEntry()

        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        await mockSTT.releaseHeldConnect()

        let startStopDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < startStopDeadline {
            let ops = await mockSTT.operations
            if ops.last == "disconnect_done" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let connectedAfterStartStop = await mockSTT.connected()
        let voiceFlagAfterStartStop = await transport.isVoiceTranscriptionConnected()
        let opsAfterStartStop = await mockSTT.operations
        XCTAssertFalse(connectedAfterStartStop, "Rapid Start -> Stop must leave transcription disconnected (no resurrection)")
        XCTAssertFalse(voiceFlagAfterStartStop)
        XCTAssertEqual(opsAfterStartStop.last, "disconnect_done")

        // Case 2: Rapid Stop -> Start while stopVoiceTranscription() is held inside disconnect().
        // Start must await prior stop lifecycle task before invoking resumeVoiceConnection()!
        session.startVoiceSession()
        let midStartDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < midStartDeadline {
            let open = await mockSTT.connected()
            if state.isVoiceActive && open { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        await mockSTT.armDisconnectHold()
        session.stopVoiceSession(triggerConsolidation: false, playCue: false)
        await mockSTT.waitForDisconnectEntry()

        // Fire Start immediately while disconnect() is still suspended.
        session.startVoiceSession()
        try await Task.sleep(nanoseconds: 35_000_000)
        let opsWhileDisconnectHeld = await mockSTT.operations
        XCTAssertEqual(opsWhileDisconnectHeld.last, "disconnect_enter", "Rapid Stop -> Start must NOT enter resumeVoiceConnection() before prior disconnect completes")

        await mockSTT.releaseHeldDisconnect()
        let stopStartDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while CFAbsoluteTimeGetCurrent() < stopStartDeadline {
            let ops = await mockSTT.operations
            let open = await mockSTT.connected()
            if ops.last == "connect_done:voice_resume" && open { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let connectedAfterStopStart = await mockSTT.connected()
        let voiceFlagAfterStopStart = await transport.isVoiceTranscriptionConnected()
        let opsAfterStopStart = await mockSTT.operations
        XCTAssertTrue(connectedAfterStopStart, "Rapid Stop -> Start must end connected after prior stop finishes")
        XCTAssertTrue(voiceFlagAfterStopStart)
        XCTAssertEqual(opsAfterStopStart.suffix(2), ["connect_enter:voice_resume", "connect_done:voice_resume"])
    }
}
