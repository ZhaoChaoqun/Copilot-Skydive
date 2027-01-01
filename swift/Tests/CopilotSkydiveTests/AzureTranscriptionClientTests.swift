import Foundation
import XCTest
@testable import CopilotSkydive

private actor TranscriptionOutboundRecorder {
    var rawPayloads: [String] = []

    func record(_ payload: String) {
        rawPayloads.append(payload)
    }

    func decodedPayloads() -> [[String: Any]] {
        rawPayloads.compactMap { raw in
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    func count() -> Int {
        rawPayloads.count
    }

    func reset() {
        rawPayloads.removeAll()
    }
}

private final class TranscriptionEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AzureTranscriptionEvent] = []

    func append(_ event: AzureTranscriptionEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var events: [AzureTranscriptionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

final class AzureTranscriptionClientTests: XCTestCase {

    // MARK: - PCM16 Helpers

    /// Generates a deterministic 24 kHz mono PCM16 chunk with a uniform sample amplitude in `[0, 1]`.
    private func makePCM16Chunk(durationMs: Int = 100, sampleRate: Int = 24_000, amplitude: Double) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        let clamped = min(1.0, max(0.0, amplitude))
        let intSample = Int16(clamping: Int((clamped * 32767.0).rounded()))
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            // Alternate sign so DC offset is zero while RMS equals `amplitude`.
            let signedSample: Int16 = (i % 2 == 0) ? intSample : -intSample
            var littleEndian = signedSample.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeTaggedSilenceChunk(tag: UInt8, durationMs: Int = 100, sampleRate: Int = 24_000) -> Data {
        // Sample value `tag` (e.g. 1..5 -> RMS ~ 0.00015, well below VAD threshold) lets tests verify exact pre-roll order.
        let sampleCount = (sampleRate * durationMs) / 1000
        let sample = Int16(tag)
        var data = Data(capacity: sampleCount * 2)
        var littleEndian = sample.littleEndian
        let bytes = withUnsafeBytes(of: &littleEndian) { Array($0) }
        for _ in 0..<sampleCount {
            data.append(contentsOf: bytes)
        }
        return data
    }

    // MARK: - 1. Supported Models

    func testSupportedTranscriptionModels() {
        XCTAssertEqual(AzureTranscriptionModel.default, .streamingASR)
        XCTAssertEqual(AzureTranscriptionModel.default.rawValue, "azure-streaming-asr")

        let allRawValues = Set(AzureTranscriptionModel.allCases.map(\.rawValue))
        let expected: Set<String> = [
            "azure-streaming-asr",
            "azure-streaming-asr-v25",
            "azure-batch-asr",
            "azure-speech",
            "azure-speech-streaming",
            "gpt-4o-transcribe"
        ]
        XCTAssertEqual(allRawValues, expected)
        XCTAssertTrue(AzureTranscriptionModel.streamingASR.supportsStreamingPartials)
        XCTAssertTrue(AzureTranscriptionModel.streamingASR.prefersClientCommit)
        XCTAssertTrue(AzureTranscriptionModel.azureSpeechStreaming.supportsStreamingPartials)
        XCTAssertFalse(AzureTranscriptionModel.gpt4oTranscribe.supportsStreamingPartials)
    }

    // MARK: - 2. Endpoint URL Builder & Auth Headers

    func testBuildWebSocketURLFromEnvConfigNormalizesOpenAIHost() throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com/"
        ])
        let url = try AzureTranscriptionClient.buildWebSocketURL(config: cfg)
        XCTAssertEqual(
            url.absoluteString,
            "wss://example-resource.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription"
        )
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "model" }))
    }

    func testBuildWebSocketURLFromCognitiveServicesAndFoundryEndpoints() throws {
        let cogCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com"
        ])
        let cogURL = try AzureTranscriptionClient.buildWebSocketURL(config: cogCfg)
        XCTAssertEqual(
            cogURL.absoluteString,
            "wss://example-resource.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription"
        )

        let foundryURL = try AzureTranscriptionClient.buildWebSocketURL(
            config: EnvConfig(values: [:]),
            endpoint: "https://my-foundry.services.ai.azure.com/"
        )
        XCTAssertEqual(
            foundryURL.absoluteString,
            "wss://my-foundry.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription"
        )

        let prefixURL = try AzureTranscriptionClient.buildWebSocketURL(
            config: EnvConfig(values: [:]),
            endpoint: "example-resource"
        )
        XCTAssertEqual(
            prefixURL.absoluteString,
            "wss://example-resource.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription"
        )
    }

    func testBuildWebSocketURLLocalhostAndCustomURLStripsModelQuery() throws {
        let localEndpointURL = try AzureTranscriptionClient.buildWebSocketURL(
            config: EnvConfig(values: [:]),
            endpoint: "http://localhost:8080"
        )
        XCTAssertEqual(
            localEndpointURL.absoluteString,
            "ws://localhost:8080/voice-live/realtime?api-version=v1&intent=transcription"
        )

        let customWithModel = try AzureTranscriptionClient.buildWebSocketURL(
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://ignored.openai.azure.com/"]),
            endpoint: "https://also-ignored.openai.azure.com/",
            customURL: "https://example-resource.openai.azure.com/voice-live/realtime?api-version=v1&model=azure-streaming-asr&trace=1"
        )
        XCTAssertEqual(
            customWithModel.absoluteString,
            "wss://example-resource.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription&trace=1"
        )

        let localCustomPath = try AzureTranscriptionClient.buildWebSocketURL(
            config: EnvConfig(values: [:]),
            customURL: "http://localhost:9001/proxy/ws?model=gpt-4o-transcribe"
        )
        XCTAssertEqual(
            localCustomPath.absoluteString,
            "ws://localhost:9001/proxy/ws?api-version=v1&intent=transcription"
        )
    }

    func testBuildWebSocketURLErrors() {
        XCTAssertThrowsError(
            try AzureTranscriptionClient.buildWebSocketURL(config: EnvConfig(values: [:]))
        ) { error in
            XCTAssertEqual(error as? AzureTranscriptionError, .missingEndpoint)
        }

        XCTAssertThrowsError(
            try AzureTranscriptionClient.buildWebSocketURL(
                config: EnvConfig(values: [:]),
                customURL: "ftp://example-resource.cognitiveservices.azure.com"
            )
        ) { error in
            guard case .invalidURL = error as? AzureTranscriptionError else {
                return XCTFail("Expected AzureTranscriptionError.invalidURL, got \(error)")
            }
        }

        XCTAssertThrowsError(
            try AzureTranscriptionClient.buildWebSocketURL(
                config: EnvConfig(values: [:]),
                customURL: "https://"
            )
        ) { error in
            guard case .invalidURL = error as? AzureTranscriptionError else {
                return XCTFail("Expected AzureTranscriptionError.invalidURL, got \(error)")
            }
        }
    }

    func testAuthHeadersDelegateToAuthProvider() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key-123"
        ])
        let client = AzureTranscriptionClient(config: cfg, auth: AuthProvider(config: cfg))
        let headers = try await client.resolveRequestHeaders()
        XCTAssertEqual(headers, ["api-key": "test-key-123"])
    }

    // MARK: - 3. session.update Payloads

    func testMakeSessionUpdatePayloadWithTurnDetectionNull() throws {
        let payload = AzureTranscriptionClient.makeSessionUpdatePayload(
            model: AzureTranscriptionModel.streamingASR.rawValue,
            language: nil,
            sampleRate: 24_000,
            turnDetectionMode: .clientEnergyVAD
        )

        XCTAssertEqual(payload["type"] as? String, "session.update")
        let session = try XCTUnwrap(payload["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "transcription")

        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])

        let format = try XCTUnwrap(input["format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "audio/pcm")
        XCTAssertEqual(format["rate"] as? Int, 24_000)

        let transcription = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(transcription["model"] as? String, "azure-streaming-asr")
        XCTAssertNil(transcription["language"], "Language should be omitted when nil")

        // Verify explicit JSON null rather than omitted key.
        XCTAssertTrue(input.keys.contains("turn_detection"))
        XCTAssertTrue(input["turn_detection"] is NSNull)

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"turn_detection\":null"), "Serialized JSON must carry explicit null: \(jsonString)")
    }

    func testMakeSessionUpdatePayloadWithLanguageAndServerVAD() throws {
        let config = AzureTranscriptionConfiguration(
            model: .azureSpeechStreaming,
            language: "zh-CN",
            sampleRate: 24_000,
            turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 320)
        )
        XCTAssertTrue(config.serverVADEnabled)

        let payload = AzureTranscriptionClient.makeSessionUpdatePayload(configuration: config)
        let session = try XCTUnwrap(payload["session"] as? [String: Any])
        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])

        let transcription = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(transcription["model"] as? String, "azure-speech-streaming")
        XCTAssertEqual(transcription["language"] as? String, "zh-CN")

        let turnDetection = try XCTUnwrap(input["turn_detection"] as? [String: Any])
        XCTAssertEqual(turnDetection["type"] as? String, "azure_semantic_vad")
        XCTAssertEqual(turnDetection["silence_duration_ms"] as? Int, 320)
    }

    func testStandaloneStreamingASRDefaultsToAutoLanguageWhenUnsetOrBlank() throws {
        let unsetCfg = EnvConfig(values: [:])
        XCTAssertNil(unsetCfg.transcriptionLanguage)
        let unsetTransCfg = ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: unsetCfg)
        XCTAssertNil(unsetTransCfg.language, "Standalone azure-streaming-asr must omit language by default for auto-detect")

        let unsetPayload = AzureTranscriptionClient.makeSessionUpdatePayload(configuration: unsetTransCfg)
        let unsetTranscription = try XCTUnwrap(
            ((unsetPayload["session"] as? [String: Any])?["audio"] as? [String: Any])
                .flatMap { ($0["input"] as? [String: Any])?["transcription"] as? [String: Any] }
        )
        XCTAssertNil(unsetTranscription["language"], "session.update must omit language when SKYDIVE_STT_LANG is unset")

        let blankCfg = EnvConfig(values: ["SKYDIVE_STT_LANG": "   "])
        XCTAssertNil(blankCfg.transcriptionLanguage)
        XCTAssertNil(ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: blankCfg).language)

        let explicitCfg = EnvConfig(values: ["SKYDIVE_STT_LANG": "en-US"])
        XCTAssertEqual(explicitCfg.transcriptionLanguage, "en-US")
        let explicitTransCfg = ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: explicitCfg)
        XCTAssertEqual(explicitTransCfg.language, "en-US")
        let explicitPayload = AzureTranscriptionClient.makeSessionUpdatePayload(configuration: explicitTransCfg)
        let explicitTranscription = try XCTUnwrap(
            ((explicitPayload["session"] as? [String: Any])?["audio"] as? [String: Any])
                .flatMap { ($0["input"] as? [String: Any])?["transcription"] as? [String: Any] }
        )
        XCTAssertEqual(explicitTranscription["language"] as? String, "en-US")
    }

    // MARK: - 4. Handshake & Pre-Ready Audio Buffering

    func testHandshakeSequenceAndAudioBufferingPriorToSessionUpdated() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.cognitiveservices.azure.com"
        ])
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            language: "zh-CN",
            turnDetectionMode: .manualCommit
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { payload in
                await recorder.record(payload)
            }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        let initialState = await client.currentHandshakeState()
        XCTAssertEqual(initialState, .awaitingSessionCreated)
        let isConnectedBeforeReady = await client.connected()
        XCTAssertFalse(isConnectedBeforeReady)

        // Buffer audio BEFORE `session.created` — nothing may be sent over the wire yet.
        // Use realistic 60 ms PCM16 chunks (2880 bytes each = 120 ms total >= 100 ms Azure minimum).
        let chunk1 = Data(repeating: 0x10, count: 2880)
        let chunk2 = Data(repeating: 0x50, count: 2880)
        await client.appendAudioPCM16(chunk1)
        let outboundCount1 = await recorder.count()
        XCTAssertEqual(outboundCount1, 0, "No outbound frames before session.created")

        // Server emits `session.created` -> client MUST send `session.update` and still withhold audio.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_001"}}"#)
        let awaitingUpdatedState = await client.currentHandshakeState()
        XCTAssertEqual(awaitingUpdatedState, .awaitingSessionUpdated)

        await client.appendAudioPCM16(chunk2)
        try await client.commitAudioBuffer()

        let bufferedBeforeUpdated = await client.bufferedChunkCount()
        XCTAssertEqual(bufferedBeforeUpdated, 2)

        let midPayloads = await recorder.decodedPayloads()
        XCTAssertEqual(midPayloads.count, 1, "Only session.update should be sent before session.updated")
        XCTAssertEqual(midPayloads[0]["type"] as? String, "session.update")
        XCTAssertTrue(collector.events.isEmpty, ".connected must wait for session.updated")

        // Server emits `session.updated` -> emit `.connected`, flush queued chunks + commit in exact FIFO order.
        let updatedJSON = """
        {
          "type": "session.updated",
          "session": {
            "id": "sess_001",
            "type": "transcription",
            "audio": {
              "input": {
                "transcription": { "model": "azure-streaming-asr" }
              }
            }
          }
        }
        """
        await client.handleServerEventJSON(updatedJSON)

        let readyState = await client.currentHandshakeState()
        XCTAssertEqual(readyState, .ready)
        let isConnectedAfterReady = await client.connected()
        XCTAssertTrue(isConnectedAfterReady)
        let bufferedAfterReady = await client.bufferedChunkCount()
        XCTAssertEqual(bufferedAfterReady, 0)

        XCTAssertEqual(collector.events, [.connected(model: "azure-streaming-asr")])

        let finalPayloads = await recorder.decodedPayloads()
        XCTAssertEqual(finalPayloads.count, 4)
        XCTAssertEqual(finalPayloads[0]["type"] as? String, "session.update")
        XCTAssertEqual(finalPayloads[1]["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(finalPayloads[1]["audio"] as? String, chunk1.base64EncodedString())
        XCTAssertEqual(finalPayloads[2]["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(finalPayloads[2]["audio"] as? String, chunk2.base64EncodedString())
        XCTAssertEqual(finalPayloads[3]["type"] as? String, "input_audio_buffer.commit")

        // After disconnect, new audio is ignored and state resets.
        await client.disconnect()
        await client.appendAudioPCM16(chunk1)
        let afterDisconnectCount = await recorder.count()
        XCTAssertEqual(afterDisconnectCount, 4)
        let afterDisconnectBuffered = await client.bufferedChunkCount()
        XCTAssertEqual(afterDisconnectBuffered, 0)
    }

    func testPreReadyAudioBufferEnforcesMaxBufferedChunksCap() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            turnDetectionMode: .manualCommit,
            maxBufferedChunks: 2
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) }
        )

        try await client.connect()
        let c1 = Data([0x01, 0x00])
        let c2 = Data([0x02, 0x00])
        let c3 = Data([0x03, 0x00])
        await client.appendAudioPCM16(c1)
        await client.appendAudioPCM16(c2)
        await client.appendAudioPCM16(c3)

        let buffered = await client.bufferedChunkCount()
        XCTAssertEqual(buffered, 2)

        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let appends = await recorder.decodedPayloads().filter { ($0["type"] as? String) == "input_audio_buffer.append" }
        XCTAssertEqual(appends.count, 2)
        XCTAssertEqual(appends[0]["audio"] as? String, c2.base64EncodedString())
        XCTAssertEqual(appends[1]["audio"] as? String, c3.base64EncodedString())
    }

    func testWaitUntilReadyResolvesOnSessionUpdatedAndFailsOnServerError() async throws {
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            outboundSenderOverride: { _ in }
        )
        try await client.connect()

        let waiter = Task {
            try await client.waitUntilReady(timeoutSeconds: 2.0)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        try await waiter.value

        // Error during handshake fails waiter immediately.
        let failingClient = AzureTranscriptionClient(
            config: cfg,
            outboundSenderOverride: { _ in }
        )
        try await failingClient.connect()
        let failWaiter = Task {
            try await failingClient.waitUntilReady(timeoutSeconds: 2.0)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await failingClient.handleServerEventJSON(#"{"type":"error","error":{"code":"invalid_model","message":"Model unavailable"}}"#)

        do {
            try await failWaiter.value
            XCTFail("Expected waitUntilReady to throw serverError")
        } catch let error as AzureTranscriptionError {
            XCTAssertEqual(error, .serverError(code: "invalid_model", message: "Model unavailable"))
        }
    }

    // MARK: - 5. Server Event Decoding

    func testServerEventDecodingIntermediateDeltaCompletedCorrelationAndErrors() async {
        let collector = TranscriptionEventCollector()
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            outboundSenderOverride: { _ in }
        )
        await client.setEventHandler { collector.append($0) }

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"  打开  "}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","delta":"打开 Microsoft Teams"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"Open"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","delta":" Safari"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)

        // Two committed turns: first completion omits item_id (correlates FIFO to item_001);
        // second completion specifies explicit item_id (item_002).
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_001"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_002"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"  打开 Microsoft Teams \n"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_002","transcript":"Open Safari"}"#)

        // Whitespace-only completed transcript emits an empty `.completed` signal so downstream
        // HUD state reliably recovers from `.transcribing` / "转写中…" back to `.listening`.
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_003"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"   "}"#)

        // Transcription failed & top-level error events.
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_004","error":{"code":"audio_too_short","message":"Buffer too short"}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"rate_limit_exceeded","message":"Too many requests"}}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"message":"Generic failure without code"}}"#)

        XCTAssertEqual(collector.events, [
            .speechStarted,
            .intermediateHypothesis("打开"),
            .intermediateHypothesis("打开 Microsoft Teams"),
            .delta("Open"),
            .delta(" Safari"),
            .speechStopped(),
            .completed(itemID: "item_001", transcript: "打开 Microsoft Teams"),
            .completed(itemID: "item_002", transcript: "Open Safari"),
            .completed(itemID: "item_003", transcript: ""),
            .error(code: "audio_too_short", message: "Buffer too short", itemID: "item_004"),
            .error(code: "rate_limit_exceeded", message: "Too many requests"),
            .error(code: nil, message: "Generic failure without code")
        ])
    }

    func testStreamingPartialTranscriptBufferTwoBufferTransitions() {
        var buffer = StreamingPartialTranscriptBuffer()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.combinedText, "")

        // delta("打开") + intermediate("日历") -> "打开日历"
        XCTAssertEqual(buffer.applyDelta("打开"), "打开")
        XCTAssertEqual(buffer.confirmedPrefix, "打开")
        XCTAssertEqual(buffer.provisionalSuffix, "")
        XCTAssertEqual(buffer.applyIntermediate("日历"), "打开日历")
        XCTAssertEqual(buffer.confirmedPrefix, "打开")
        XCTAssertEqual(buffer.provisionalSuffix, "日历")

        // intermediate("") clears provisionalSuffix back to confirmedPrefix ("打开")
        XCTAssertEqual(buffer.applyIntermediate(""), "打开")
        XCTAssertEqual(buffer.confirmedPrefix, "打开")
        XCTAssertEqual(buffer.provisionalSuffix, "")

        // Reset and test English spacing + consecutive intermediate replacement
        buffer.reset()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.applyDelta("open"), "open")
        XCTAssertEqual(buffer.applyIntermediate(" safari"), "open safari")
        XCTAssertEqual(buffer.applyIntermediate(" settings"), "open settings")
        XCTAssertEqual(buffer.confirmedPrefix, "open")
        XCTAssertEqual(buffer.provisionalSuffix, " settings")

        // Next delta supersedes prior provisional suffix without double-duplicating
        buffer.reset()
        XCTAssertEqual(buffer.applyIntermediate("open saf"), "open saf")
        XCTAssertEqual(buffer.applyDelta("open"), "open")
        XCTAssertEqual(buffer.confirmedPrefix, "open")
        XCTAssertEqual(buffer.provisionalSuffix, "")
        XCTAssertEqual(buffer.applyIntermediate(" safari"), "open safari")
    }

    func testVoiceLiveV1IntermediateWireFieldParsingAndEmptyClear() async {
        let collector = TranscriptionEventCollector()
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            outboundSenderOverride: { _ in }
        )
        await client.setEventHandler { collector.append($0) }

        // Exact Voice Live v1 server wire JSON using `intermediate` (NO `transcript` key).
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","intermediate":"打开日历"}"#)
        // Explicit empty `intermediate` MUST emit "" (never dropped and never falls back to `transcript`).
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_1","intermediate":"","transcript":"should_be_ignored"}"#)
        // Leading spaces in `intermediate` after a delta MUST be preserved verbatim.
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"open"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":" safari"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":" settings"}"#)
        // Whitespace-only `intermediate` normalizes to "" to clear provisional suffix cleanly.
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","item_id":"item_2","intermediate":"   "}"#)

        XCTAssertEqual(collector.events, [
            .intermediateHypothesis("打开日历", itemID: "item_1"),
            .intermediateHypothesis("", itemID: "item_1"),
            .delta("open", itemID: "item_2"),
            .intermediateHypothesis(" safari", itemID: "item_2"),
            .intermediateHypothesis(" settings", itemID: "item_2"),
            .intermediateHypothesis("", itemID: "item_2")
        ])
    }

    // MARK: - 6. ClientEnergyVAD Pure Logic & Client Integration

    func testClientEnergyVADEnergyAndThresholdMath() {
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        let silenceEnergy = ClientEnergyVAD.computeEnergy(pcm16Data: silence)
        XCTAssertEqual(silenceEnergy.rms, 0.0, accuracy: 1e-9)
        XCTAssertEqual(silenceEnergy.dBFS, -120.0, accuracy: 1e-6)

        let loud = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let loudEnergy = ClientEnergyVAD.computeEnergy(pcm16Data: loud)
        XCTAssertEqual(loudEnergy.rms, 0.25, accuracy: 1e-3)
        XCTAssertEqual(loudEnergy.dBFS, 20.0 * log10(0.25), accuracy: 0.1)

        // Negative dBFS threshold converts identically to normalized linear RMS.
        let dbfsConfig = ClientEnergyVAD.Configuration(speechStartThreshold: -20.0)
        XCTAssertEqual(dbfsConfig.effectiveStartRMS, 0.1, accuracy: 1e-6)
    }

    func testClientEnergyVADPreRollSpeechDetectionAndAutoCommit() {
        let vadConfig = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 300,
            minSpeechMs: 200,
            maxTurnSeconds: 10.0,
            preRollChunks: 2,
            minOnsetFrames: 1
        )
        let vad = ClientEnergyVAD(configuration: vadConfig)

        let s1 = makeTaggedSilenceChunk(tag: 1)
        let s2 = makeTaggedSilenceChunk(tag: 2)
        let s3 = makeTaggedSilenceChunk(tag: 3)
        let v1 = makePCM16Chunk(durationMs: 100, amplitude: 0.20)
        let v2 = makePCM16Chunk(durationMs: 100, amplitude: 0.18)
        let v3 = makePCM16Chunk(durationMs: 100, amplitude: 0.22)
        let q1 = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        // 3 silent chunks -> ring buffer keeps only the newest 2 (`s2`, `s3`), nothing transmitted yet.
        XCTAssertTrue(vad.process(s1).chunksToSend.isEmpty)
        XCTAssertTrue(vad.process(s2).chunksToSend.isEmpty)
        let d3 = vad.process(s3)
        XCTAssertTrue(d3.chunksToSend.isEmpty)
        XCTAssertEqual(vad.preRollCount, 2)

        // First speech frame flushes `[s2, s3, v1]` and signals speech start.
        let startDecision = vad.process(v1)
        XCTAssertTrue(startDecision.didStartSpeech)
        XCTAssertTrue(startDecision.isSpeaking)
        XCTAssertFalse(startDecision.shouldCommit)
        XCTAssertEqual(startDecision.chunksToSend, [s2, s3, v1])

        // Brief 100 ms pause (< 300 ms silenceDurationMs) does NOT end speech.
        let pauseDecision = vad.process(q1)
        XCTAssertTrue(pauseDecision.isSpeaking)
        XCTAssertFalse(pauseDecision.didEndSpeech)
        XCTAssertFalse(pauseDecision.shouldCommit)
        XCTAssertEqual(pauseDecision.chunksToSend, [q1])

        // Resuming speech resets trailing silence counter and meets minSpeechMs (300 ms total speech).
        let resume1 = vad.process(v2)
        XCTAssertTrue(resume1.isSpeaking)
        XCTAssertEqual(vad.trailingSilenceMs, 0.0, accuracy: 1e-6)
        _ = vad.process(v3)

        // 300 ms of trailing silence (3 x 100 ms) triggers speech end + commit.
        XCTAssertFalse(vad.process(q1).shouldCommit)
        XCTAssertFalse(vad.process(q1).shouldCommit)
        let endDecision = vad.process(q1)
        XCTAssertTrue(endDecision.didEndSpeech)
        XCTAssertFalse(endDecision.isSpeaking)
        XCTAssertTrue(endDecision.shouldCommit)
        XCTAssertFalse(endDecision.shouldClearBuffer)
        XCTAssertEqual(endDecision.chunksToSend, [q1])
    }

    func testClientEnergyVADRejectsShortClickBelowMinSpeechMs() {
        let vad = ClientEnergyVAD(configuration: .init(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 200,
            minSpeechMs: 250,
            maxTurnSeconds: 10.0,
            preRollChunks: 1,
            minOnsetFrames: 1
        ))

        let click = makePCM16Chunk(durationMs: 100, amplitude: 0.30)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        let dStart = vad.process(click)
        XCTAssertTrue(dStart.didStartSpeech)

        _ = vad.process(silence)
        let dEnd = vad.process(silence)
        XCTAssertTrue(dEnd.didEndSpeech)
        XCTAssertFalse(dEnd.shouldCommit, "100 ms burst below 250 ms minSpeechMs must not commit")
        XCTAssertTrue(dEnd.shouldClearBuffer, "Short burst should clear server input audio buffer")
        XCTAssertTrue(dEnd.chunksToSend.isEmpty)
    }

    /// Generates a 40 ms PCM16 chunk containing a crisp short keyboard impulse (e.g. 1.5 ms spike)
    /// whose RMS exceeds `0.018` while its crest factor (`peak / rms`) exceeds `4.5`.
    private func makeKeyboardImpulseChunk(
        durationMs: Int = 40,
        impulseMs: Double = 1.5,
        sampleRate: Int = 24_000,
        peakAmplitude: Double = 0.70
    ) -> Data {
        let totalSamples = (sampleRate * durationMs) / 1000
        let impulseSamples = max(1, Int((Double(sampleRate) * impulseMs / 1000.0).rounded()))
        let peakInt = Int16(clamping: Int((min(1.0, peakAmplitude) * 32767.0).rounded()))
        var data = Data(capacity: totalSamples * 2)
        for i in 0..<totalSamples {
            let sample: Int16
            if i < impulseSamples {
                sample = (i % 2 == 0) ? peakInt : -peakInt
            } else {
                sample = 0
            }
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Generates a realistic 40 ms voiced speech sine-wave chunk (crest factor ~= 1.414 <= 4.5).
    private func makeVoicedSineChunk(
        durationMs: Int = 40,
        sampleRate: Int = 24_000,
        frequencyHz: Double = 220.0,
        amplitude: Double = 0.16
    ) -> Data {
        let sampleCount = (sampleRate * durationMs) / 1000
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let v = amplitude * sin(2.0 * .pi * frequencyHz * Double(i) / Double(sampleRate))
            let sample = Int16(clamping: Int((v * 32767.0).rounded()))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    func testKeyboardImpulseFilteredByCrestFactorAndConsecutiveFramesWhileSpeechTriggersCleanly() {
        let vad = ClientEnergyVAD(configuration: .default)
        XCTAssertEqual(vad.configuration.minOnsetFrames, 2)
        XCTAssertEqual(vad.configuration.maxOnsetCrestFactor, 4.5, accuracy: 1e-6)

        // 1. Sharp mechanical keyboard clicks (high crest factor > 4.5) must NEVER trigger speech onset,
        //    even when RMS exceeds the static speechStartThreshold (0.018).
        let keyClick = makeKeyboardImpulseChunk(durationMs: 40, impulseMs: 1.5, peakAmplitude: 0.70)
        let metrics = ClientEnergyVAD.computeEnergyMetrics(pcm16Data: keyClick)
        XCTAssertGreaterThan(metrics.rms, vad.configuration.effectiveStartRMS)
        XCTAssertGreaterThan(metrics.crestFactor, 4.5, "Keyboard spike must exhibit crest factor > 4.5")

        for _ in 0..<5 {
            let d = vad.process(keyClick)
            XCTAssertFalse(d.didStartSpeech, "High-crest keyboard spike must not trigger speechStarted")
            XCTAssertFalse(d.isSpeaking)
            XCTAssertTrue(d.chunksToSend.isEmpty)
        }

        // 2. Single-frame (40ms) dull thud (crest factor <= 4.5) followed by silence must NOT trigger speech onset
        //    because minOnsetFrames requires 2 consecutive active frames (80ms).
        let dullThud = makeVoicedSineChunk(durationMs: 40, amplitude: 0.20)
        let silence40 = makePCM16Chunk(durationMs: 40, amplitude: 0.0)
        let thudDecision = vad.process(dullThud)
        XCTAssertFalse(thudDecision.didStartSpeech, "Single 40ms frame must stay tentative until 2nd consecutive frame")
        XCTAssertFalse(thudDecision.isSpeaking)
        XCTAssertTrue(thudDecision.chunksToSend.isEmpty)
        XCTAssertEqual(vad.pendingOnsetCount, 1)

        let postThudSilence = vad.process(silence40)
        XCTAssertFalse(postThudSilence.didStartSpeech)
        XCTAssertFalse(postThudSilence.isSpeaking)
        XCTAssertEqual(vad.pendingOnsetCount, 0)

        // 3. Normal 40ms human speech (2 consecutive frames = 80ms) triggers didStartSpeech and flushes pre-roll + both onset frames!
        vad.reset()
        let pre1 = makeTaggedSilenceChunk(tag: 1, durationMs: 40)
        let pre2 = makeTaggedSilenceChunk(tag: 2, durationMs: 40)
        let voice1 = makeVoicedSineChunk(durationMs: 40, frequencyHz: 180, amplitude: 0.14)
        let voice2 = makeVoicedSineChunk(durationMs: 40, frequencyHz: 240, amplitude: 0.16)

        _ = vad.process(pre1)
        _ = vad.process(pre2)
        let d1 = vad.process(voice1)
        XCTAssertFalse(d1.didStartSpeech)
        XCTAssertFalse(d1.isSpeaking)
        XCTAssertTrue(d1.chunksToSend.isEmpty)

        let d2 = vad.process(voice2)
        XCTAssertTrue(d2.didStartSpeech, "2nd consecutive 40ms voiced frame must confirm speech onset")
        XCTAssertTrue(d2.isSpeaking)
        XCTAssertEqual(d2.chunksToSend, [pre1, pre2, voice1, voice2], "Must flush pre-roll + both onset frames without clipping")
        XCTAssertEqual(vad.speechDurationMs, 80.0, accuracy: 1e-3)
    }

    func testDynamicNoiseFloorElevatesOnsetThresholdUnderSteadyAmbientHum() {
        let vad = ClientEnergyVAD(configuration: .default)
        // 60 frames (2.4s) of steady 0.015 RMS background fan hum (< static 0.018)
        let fanHum = makePCM16Chunk(durationMs: 40, amplitude: 0.015)
        for _ in 0..<60 {
            let d = vad.process(fanHum)
            XCTAssertFalse(d.isSpeaking)
        }
        XCTAssertGreaterThan(vad.noiseFloorRMS, 0.012)
        XCTAssertGreaterThan(vad.effectiveOnsetThreshold, 0.030, "Steady ambient hum should smoothly elevate onset threshold")

        // Slight hum fluctuation (0.025) does not false-trigger; clear speech (0.12) triggers cleanly in 2 frames.
        let humSpike = makePCM16Chunk(durationMs: 40, amplitude: 0.025)
        XCTAssertFalse(vad.process(humSpike).isSpeaking)
        XCTAssertFalse(vad.process(humSpike).isSpeaking)

        let speech = makeVoicedSineChunk(durationMs: 40, amplitude: 0.12)
        _ = vad.process(speech)
        let onset = vad.process(speech)
        XCTAssertTrue(onset.didStartSpeech)
        XCTAssertTrue(onset.isSpeaking)
    }

    func testShortNoiseClearBufferNeverEmitsSpeechStoppedPreventingHUDFreeze() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadCfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 120,
            minSpeechMs: 250,
            maxTurnSeconds: 10.0,
            preRollChunks: 1,
            minOnsetFrames: 2
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: vadCfg
            ),
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        // 3 x 40ms (= 120ms) passes 2-frame onset, emits .speechStarted, but remains < 250ms minSpeechMs.
        let shortNoise = makeVoicedSineChunk(durationMs: 40, amplitude: 0.20)
        let silence40 = makePCM16Chunk(durationMs: 40, amplitude: 0.0)
        await client.appendAudioPCM16(shortNoise)
        await client.appendAudioPCM16(shortNoise)
        await client.appendAudioPCM16(shortNoise)

        // 3 x 40ms (= 120ms) silence triggers shouldClearBuffer == true.
        await client.appendAudioPCM16(silence40)
        await client.appendAudioPCM16(silence40)
        await client.appendAudioPCM16(silence40)

        let types = await recorder.decodedPayloads().compactMap { $0["type"] as? String }
        XCTAssertTrue(types.contains("input_audio_buffer.clear"), "Short noise below minSpeechMs must clear server buffer")
        XCTAssertFalse(types.contains("input_audio_buffer.commit"), "Short noise must NOT commit")
        XCTAssertEqual(collector.events.filter { $0 == .speechStarted }.count, 1)
        XCTAssertEqual(
            collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count,
            0,
            "shouldClearBuffer must NEVER emit .speechStopped (otherwise AgentSession HUD stalls permanently in '转写中…')"
        )

        // Also verify flushTurnIfSpeaking on < minSpeechMs clears silently without emitting .speechStopped.
        collector.clear()
        await client.appendAudioPCM16(shortNoise)
        await client.appendAudioPCM16(shortNoise) // 80ms < 250ms
        try await client.flushTurnIfSpeaking()
        XCTAssertEqual(collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count, 0)
    }

    func testClientEnergyVADForcesCommitAtMaxTurnSeconds() {
        let vad = ClientEnergyVAD(configuration: .init(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 600,
            minSpeechMs: 100,
            maxTurnSeconds: 0.4,
            preRollChunks: 0
        ))

        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.20)
        XCTAssertFalse(vad.process(speech).shouldCommit) // 100 ms
        XCTAssertFalse(vad.process(speech).shouldCommit) // 200 ms
        XCTAssertFalse(vad.process(speech).shouldCommit) // 300 ms

        let capDecision = vad.process(speech) // 400 ms == maxTurnSeconds
        XCTAssertTrue(capDecision.didEndSpeech)
        XCTAssertTrue(capDecision.shouldCommit)
        XCTAssertFalse(capDecision.isSpeaking)
        XCTAssertEqual(capDecision.chunksToSend, [speech])
    }

    func testClientEndToEndClientEnergyVADAutoCommitAndServerTranscriptionFlow() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com/"
        ])
        let vadCfg = ClientEnergyVAD.Configuration(
            sampleRate: 24_000,
            speechStartThreshold: 0.05,
            silenceDurationMs: 200,
            minSpeechMs: 200,
            maxTurnSeconds: 10.0,
            preRollChunks: 1
        )
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            language: "zh-CN",
            turnDetectionMode: .clientEnergyVAD,
            vadConfiguration: vadCfg
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        // Complete GA v1 handshake.
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_vad"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_vad","audio":{"input":{"transcription":{"model":"azure-streaming-asr"}}}}}"#)

        let preRoll = makeTaggedSilenceChunk(tag: 4)
        let speech1 = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let speech2 = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let silence1 = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        let silence2 = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        await client.appendAudioPCM16(preRoll)  // Buffered locally as pre-roll (not yet sent)
        let countAfterPreRoll = await recorder.count()
        XCTAssertEqual(countAfterPreRoll, 1, "Only session.update sent while silent")

        await client.appendAudioPCM16(speech1)  // Flushes preRoll + speech1
        await client.appendAudioPCM16(speech2)  // Sends speech2
        await client.appendAudioPCM16(silence1) // Sends silence1 (100 ms)
        await client.appendAudioPCM16(silence2) // Sends silence2 (200 ms) + auto-commits!

        let outbound = await recorder.decodedPayloads()
        // Expected: session.update, append(preRoll), append(speech1), append(speech2), append(silence1), append(silence2), commit
        XCTAssertEqual(outbound.count, 7)
        XCTAssertEqual(outbound[0]["type"] as? String, "session.update")
        XCTAssertEqual(outbound[1]["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(outbound[1]["audio"] as? String, preRoll.base64EncodedString())
        XCTAssertEqual(outbound[2]["audio"] as? String, speech1.base64EncodedString())
        XCTAssertEqual(outbound[3]["audio"] as? String, speech2.base64EncodedString())
        XCTAssertEqual(outbound[4]["audio"] as? String, silence1.base64EncodedString())
        XCTAssertEqual(outbound[5]["audio"] as? String, silence2.base64EncodedString())
        XCTAssertEqual(outbound[6]["type"] as? String, "input_audio_buffer.commit")

        // Server acknowledges commit and streams intermediate + completed transcript.
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"item_vad_1"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","transcript":"打开日历"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"打开日历查看明天会议"}"#)

        XCTAssertEqual(collector.events.count, 5)
        XCTAssertEqual(collector.events[0], .connected(model: "azure-streaming-asr"))
        XCTAssertEqual(collector.events[1], .speechStarted)
        if case .speechStopped(let latencyMs, let metrics) = collector.events[2] {
            XCTAssertEqual(try XCTUnwrap(latencyMs), 200.0, accuracy: 0.5)
            let m = try XCTUnwrap(metrics)
            XCTAssertEqual(m.frameCount, 2)
            XCTAssertEqual(m.speechDurationMs, 200.0, accuracy: 0.5)
            XCTAssertGreaterThan(m.peakRMS, 0.20)
        } else {
            XCTFail("Expected .speechStopped with latency & metrics, got \(collector.events[2])")
        }
        XCTAssertEqual(collector.events[3], .intermediateHypothesis("打开日历"))
        if case .completed(let itemID, let transcript, let metrics) = collector.events[4] {
            XCTAssertEqual(itemID, "item_vad_1")
            XCTAssertEqual(transcript, "打开日历查看明天会议")
            XCTAssertNotNil(metrics)
        } else {
            XCTFail("Expected .completed, got \(collector.events[4])")
        }
    }

    func testServerVADModeStreamsAllFramesDirectlyWithoutClientCommit() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let clientConfig = AzureTranscriptionConfiguration(
            model: .azureSpeechStreaming,
            turnDetectionMode: .serverVAD(type: "server_vad", silenceDurationMs: 400)
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        await client.appendAudioPCM16(silence)
        await client.appendAudioPCM16(speech)
        await client.appendAudioPCM16(silence)

        let payloads = await recorder.decodedPayloads()
        let types = payloads.compactMap { $0["type"] as? String }
        XCTAssertEqual(types, [
            "session.update",
            "input_audio_buffer.append",
            "input_audio_buffer.append",
            "input_audio_buffer.append"
        ])

        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_started"}"#)
        await client.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        XCTAssertEqual(collector.events, [
            .connected(model: "azure-speech-streaming"),
            .speechStarted,
            .speechStopped()
        ])
    }

    func testFlushTurnIfSpeakingCommitsInProgressUtterance() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            turnDetectionMode: .clientEnergyVAD,
            vadConfiguration: .init(speechStartThreshold: 0.05, silenceDurationMs: 600, minSpeechMs: 150, preRollChunks: 0)
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        await client.appendAudioPCM16(speech)
        await client.appendAudioPCM16(speech)

        // User taps mute before trailing silence finishes -> flushTurnIfSpeaking commits immediately.
        try await client.flushTurnIfSpeaking()

        let types = await recorder.decodedPayloads().compactMap { $0["type"] as? String }
        XCTAssertEqual(types, [
            "session.update",
            "input_audio_buffer.append",
            "input_audio_buffer.append",
            "input_audio_buffer.commit"
        ])
        XCTAssertEqual(collector.events.count, 3)
        XCTAssertEqual(collector.events[0], .connected(model: "azure-streaming-asr"))
        XCTAssertEqual(collector.events[1], .speechStarted)
        if case .speechStopped(let latencyMs, let metrics) = collector.events[2] {
            XCTAssertEqual(try XCTUnwrap(latencyMs), 0.0, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(metrics).frameCount, 2)
        } else {
            XCTFail("Expected .speechStopped, got \(collector.events[2])")
        }
    }

    func testBufferedSpeechPriorToSessionUpdatedFlushesThroughClientEnergyVAD() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let clientConfig = AzureTranscriptionConfiguration(
            model: .streamingASR,
            turnDetectionMode: .clientEnergyVAD,
            vadConfiguration: .init(
                sampleRate: 24_000,
                speechStartThreshold: 0.05,
                silenceDurationMs: 200,
                minSpeechMs: 200,
                maxTurnSeconds: 10.0,
                preRollChunks: 1
            )
        )
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: clientConfig,
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)

        // Entire utterance arrives before `session.updated` completes.
        let preRoll = makeTaggedSilenceChunk(tag: 2)
        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        await client.appendAudioPCM16(preRoll)
        await client.appendAudioPCM16(speech)
        await client.appendAudioPCM16(speech)
        await client.appendAudioPCM16(silence)
        await client.appendAudioPCM16(silence)

        let beforeUpdatedCount = await recorder.count()
        XCTAssertEqual(beforeUpdatedCount, 1, "Only session.update should be sent prior to session.updated")
        XCTAssertTrue(collector.events.isEmpty)

        // Once `session.updated` arrives, `.connected` fires first, then buffered chunks flush through VAD & auto-commit.
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let types = await recorder.decodedPayloads().compactMap { $0["type"] as? String }
        XCTAssertEqual(types, [
            "session.update",
            "input_audio_buffer.append", // preRoll
            "input_audio_buffer.append", // speech 1
            "input_audio_buffer.append", // speech 2
            "input_audio_buffer.append", // silence 1
            "input_audio_buffer.append", // silence 2
            "input_audio_buffer.commit"
        ])
        XCTAssertEqual(collector.events.count, 3)
        XCTAssertEqual(collector.events[0], .connected(model: "azure-streaming-asr"))
        XCTAssertEqual(collector.events[1], .speechStarted)
        if case .speechStopped(let latencyMs, let metrics) = collector.events[2] {
            XCTAssertEqual(try XCTUnwrap(latencyMs), 200.0, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(metrics).frameCount, 2)
        } else {
            XCTFail("Expected .speechStopped, got \(collector.events[2])")
        }
    }

    func testUpdateSessionAfterReadySendsUpdatedPayloadWithoutDuplicateConnectedEvent() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(model: .streamingASR),
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let updatedConfig = AzureTranscriptionConfiguration(
            model: .streamingASRV25,
            language: "en-US",
            turnDetectionMode: .serverVAD(type: "server_vad", silenceDurationMs: 450)
        )
        try await client.updateSession(updatedConfig)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"audio":{"input":{"transcription":{"model":"azure-streaming-asr-v25"}}}}}"#)

        let activeModel = await client.activeModelName()
        XCTAssertEqual(activeModel, "azure-streaming-asr-v25")
        XCTAssertEqual(collector.events, [.connected(model: "azure-streaming-asr")])

        let payloads = await recorder.decodedPayloads()
        XCTAssertEqual(payloads.count, 2)
        XCTAssertEqual(payloads[0]["type"] as? String, "session.update")
        XCTAssertEqual(payloads[1]["type"] as? String, "session.update")
    }

    func testMeasuredEndpointLatencyForClientVADSmartTurnAndServerVAD() async throws {
        // 1. Client energy VAD measures actual trailing silence (200ms), NOT a hardcoded config default.
        let vadRecorder = TranscriptionOutboundRecorder()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let vadClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .init(
                    sampleRate: 24_000,
                    speechStartThreshold: 0.05,
                    silenceDurationMs: 200,
                    minSpeechMs: 200,
                    maxTurnSeconds: 10.0,
                    preRollChunks: 0
                )
            ),
            outboundSenderOverride: { await vadRecorder.record($0) }
        )
        try await vadClient.connect()
        await vadClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await vadClient.handleServerEventJSON(#"{"type":"session.updated"}"#)

        let speech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let silence = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        await vadClient.appendAudioPCM16(speech)
        await vadClient.appendAudioPCM16(speech)
        await vadClient.appendAudioPCM16(silence)
        await vadClient.appendAudioPCM16(silence)

        let measuredVAD = try XCTUnwrap(vadClient.consumeLastEndpointLatencyMs())
        XCTAssertEqual(measuredVAD, 200.0, accuracy: 0.5)

        // 2. Smart-Turn predictor records trailingSilenceMs + inferenceMs.
        struct StubPredictor: AcousticTurnPredictor {
            func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? { 0.92 }
            func predictEndOfTurnWithTiming(pcm24kMono: [Int16]) -> AcousticTurnPrediction? {
                AcousticTurnPrediction(probability: 0.92, inferenceMs: 18.5)
            }
        }
        let smartVAD = ClientEnergyVAD(
            configuration: .init(
                sampleRate: 24_000,
                speechStartThreshold: 0.05,
                silenceDurationMs: 500,
                minSpeechMs: 200,
                maxTurnSeconds: 10.0,
                preRollChunks: 0,
                smartTurnProbeSilenceMs: 200,
                smartTurnRecheckIntervalMs: 100,
                smartTurnThreshold: 0.5,
                smartTurnMaxSilenceMs: 1500
            ),
            predictor: StubPredictor()
        )
        _ = smartVAD.process(speech)
        _ = smartVAD.process(speech)
        _ = smartVAD.process(silence)
        let endDecision = smartVAD.process(silence)
        XCTAssertTrue(endDecision.didEndSpeech)
        XCTAssertEqual(try XCTUnwrap(endDecision.endpointLatencyMs), 218.5, accuracy: 0.5)

        // 3. Server VAD pushes nil (unmeasured locally).
        let serverClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .azureSpeechStreaming,
                turnDetectionMode: .serverVAD(type: "server_vad", silenceDurationMs: 400)
            ),
            outboundSenderOverride: { _ in }
        )
        try await serverClient.connect()
        await serverClient.handleServerEventJSON(#"{"type":"session.created"}"#)
        await serverClient.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await serverClient.handleServerEventJSON(#"{"type":"input_audio_buffer.speech_stopped"}"#)
        XCTAssertNil(serverClient.consumeLastEndpointLatencyMs())
    }

    // MARK: - 7. P0: 900s Idle Timeout Silent Dormancy & Zero-Clipping Auto-Reconnect

    func testSessionIdleTimeoutAndFollowUpSocketCloseEntersDormantSilently() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD
            ),
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_idle_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_idle_1"}}"#)

        // Azure Voice Live sends `session_idle_timeout` after 900s of silence, followed ~30ms later by socket EOF.
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Session closed due to idle timeout"}}"#)
        await client.simulateTransportDropForTesting(reason: "Socket is not connected")

        let state = await client.currentHandshakeState()
        let isConnected = await client.connected()
        let reconnects = await client.totalReconnectCount()
        XCTAssertEqual(state, .dormant)
        XCTAssertTrue(isConnected, "Logical session remains connected during silent dormancy")
        XCTAssertEqual(reconnects, 0)
        XCTAssertEqual(
            collector.events,
            [.connected(model: "azure-streaming-asr")],
            "Dormancy must NOT surface .error or .disconnected events to the UI"
        )
    }

    func testSilenceWhileDormantRollsPreRollWithoutReconnecting() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .init(
                    sampleRate: 24_000,
                    speechStartThreshold: 0.05,
                    silenceDurationMs: 200,
                    minSpeechMs: 200,
                    maxTurnSeconds: 10.0,
                    preRollChunks: 2
                )
            ),
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle timeout"}}"#)

        let baselineOutboundCount = await recorder.count()
        await client.appendAudioPCM16(makeTaggedSilenceChunk(tag: 1))
        await client.appendAudioPCM16(makeTaggedSilenceChunk(tag: 2))
        await client.appendAudioPCM16(makeTaggedSilenceChunk(tag: 3))

        let state = await client.currentHandshakeState()
        let reconnects = await client.totalReconnectCount()
        let buffered = await client.bufferedChunkCount()
        let finalOutboundCount = await recorder.count()

        XCTAssertEqual(state, .dormant)
        XCTAssertEqual(reconnects, 0, "Pure silence while dormant must NOT trigger reconnects")
        XCTAssertEqual(buffered, 0)
        XCTAssertEqual(finalOutboundCount, baselineOutboundCount)
        XCTAssertEqual(collector.events, [.connected(model: "azure-streaming-asr")])
    }

    func testSpeechWhileDormantWakesReconnectsAndFlushesPreRollWithoutDoubleVAD() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let headerRefreshCount = LockedCounter()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .init(
                    sampleRate: 24_000,
                    speechStartThreshold: 0.05,
                    silenceDurationMs: 200,
                    minSpeechMs: 200,
                    maxTurnSeconds: 10.0,
                    preRollChunks: 2
                )
            ),
            headersOverride: {
                headerRefreshCount.increment()
                return ["Authorization": "Bearer refreshed-token"]
            },
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"900s idle timeout"}}"#)
        await client.simulateTransportDropForTesting(reason: "Socket closed")

        let countBeforeWake = await recorder.count()
        XCTAssertEqual(countBeforeWake, 1) // initial session.update

        // Silence rolls the 2-chunk pre-roll buffer cleanly while dormant (`s2`, `s3` retained).
        let s1 = makeTaggedSilenceChunk(tag: 1)
        let s2 = makeTaggedSilenceChunk(tag: 2)
        let s3 = makeTaggedSilenceChunk(tag: 3)
        let speech1 = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let speech2 = makePCM16Chunk(durationMs: 100, amplitude: 0.22)
        let silence1 = makePCM16Chunk(durationMs: 100, amplitude: 0.0)
        let silence2 = makePCM16Chunk(durationMs: 100, amplitude: 0.0)

        await client.appendAudioPCM16(s1)
        await client.appendAudioPCM16(s2)
        await client.appendAudioPCM16(s3)

        // Speech onset requires 2 consecutive active frames (no false wake on single keyboard click).
        await client.appendAudioPCM16(speech1)
        let stateAfterFirstFrame = await client.currentHandshakeState()
        XCTAssertEqual(stateAfterFirstFrame, .dormant, "Single frame stays tentative while dormant")

        // Second consecutive active frame confirms speech onset, emits `.speechStarted`, queues `[s2, s3, speech1, speech2]` as rawAudio, and starts reconnect.
        await client.appendAudioPCM16(speech2)
        let stateAfterOnset = await client.currentHandshakeState()
        let reconnectsAfterOnset = await client.totalReconnectCount()
        let bufferedAfterOnset = await client.bufferedChunkCount()
        XCTAssertEqual(stateAfterOnset, .awaitingSessionCreated)
        XCTAssertEqual(reconnectsAfterOnset, 1)
        XCTAssertEqual(bufferedAfterOnset, 4, "Must buffer pre-roll [s2, s3] + onset [speech1, speech2] without clipping")

        // Trailing silence arrives while handshake is still in flight.
        await client.appendAudioPCM16(silence1)
        await client.appendAudioPCM16(silence2)

        // Complete reconnect handshake; buffered rawAudio + commit flush directly with ZERO double-VAD.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_woken_2"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_woken_2"}}"#)

        let finalState = await client.currentHandshakeState()
        let finalReconnects = await client.totalReconnectCount()
        XCTAssertEqual(finalState, .ready)
        XCTAssertEqual(finalReconnects, 1, "Must not trigger duplicate reconnect attempts")

        let allPayloads = await recorder.decodedPayloads()
        let wakePayloads = Array(allPayloads.dropFirst(countBeforeWake))
        let wakeTypes = wakePayloads.compactMap { $0["type"] as? String }
        XCTAssertEqual(wakeTypes, [
            "session.update",
            "input_audio_buffer.append", // s2 pre-roll
            "input_audio_buffer.append", // s3 pre-roll
            "input_audio_buffer.append", // speech1
            "input_audio_buffer.append", // speech2
            "input_audio_buffer.append", // silence1
            "input_audio_buffer.append", // silence2
            "input_audio_buffer.commit"
        ])
        XCTAssertEqual(wakePayloads[1]["audio"] as? String, s2.base64EncodedString())
        XCTAssertEqual(wakePayloads[2]["audio"] as? String, s3.base64EncodedString())
        XCTAssertEqual(wakePayloads[3]["audio"] as? String, speech1.base64EncodedString())
        XCTAssertEqual(wakePayloads[4]["audio"] as? String, speech2.base64EncodedString())
        XCTAssertEqual(wakePayloads[5]["audio"] as? String, silence1.base64EncodedString())
        XCTAssertEqual(wakePayloads[6]["audio"] as? String, silence2.base64EncodedString())

        // Verify .speechStarted and .speechStopped each fired exactly once (no double-VAD during flush).
        XCTAssertEqual(collector.events.filter { $0 == .speechStarted }.count, 1)
        XCTAssertEqual(collector.events.filter { if case .speechStopped = $0 { return true }; return false }.count, 1)
        XCTAssertFalse(collector.events.contains {
            if case .error = $0 { return true }
            if case .disconnected = $0 { return true }
            return false
        })

        // Allow async headersOverride refresh task to complete and confirm token refresh occurred.
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertGreaterThanOrEqual(headerRefreshCount.value, 2, "Reconnect should refresh auth headers")
    }

    func testExplicitDisconnectNeverAutoReconnectsFromDormantOrDrop() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                vadConfiguration: .init(speechStartThreshold: 0.05, silenceDurationMs: 200, minSpeechMs: 100, preRollChunks: 1)
            ),
            outboundSenderOverride: { await recorder.record($0) },
            reconnectBackoffSeconds: [0.01, 0.01, 0.01]
        )
        await client.setEventHandler { collector.append($0) }

        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created"}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle timeout"}}"#)

        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)

        // User explicitly disconnects -> must NEVER auto-reconnect on speech, commit, or socket close.
        await client.disconnect()
        let outboundAtDisconnect = await recorder.count()

        await client.appendAudioPCM16(makePCM16Chunk(durationMs: 100, amplitude: 0.30))
        await client.simulateTransportDropForTesting(reason: "Socket closed after explicit disconnect")

        do {
            try await client.commitAudioBuffer()
            XCTFail("Expected commitAudioBuffer after explicit disconnect to throw notConnected")
        } catch let error as AzureTranscriptionError {
            XCTAssertEqual(error, .notConnected)
        }

        try await Task.sleep(nanoseconds: 50_000_000)

        let finalState = await client.currentHandshakeState()
        let isConnected = await client.connected()
        let reconnects = await client.totalReconnectCount()
        let finalOutbound = await recorder.count()

        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(isConnected)
        XCTAssertEqual(reconnects, 0)
        XCTAssertEqual(finalOutbound, outboundAtDisconnect)
        XCTAssertEqual(collector.events, [.connected(model: "azure-streaming-asr")])
    }

    // MARK: - 8. Proactive Dormant Wake (`wakeIfDormant`) & WebSocket Keepalive Ping Lifecycle

    func testWakeIfDormantProactivelyWakesDormantClientToReadyWithoutSpeechFrames() async throws {
        let recorder = TranscriptionOutboundRecorder()
        let collector = TranscriptionEventCollector()
        let headerRefreshCount = LockedCounter()
        let dormancyStates = LockedArray<Bool>()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0
            ),
            headersOverride: {
                headerRefreshCount.increment()
                return ["Authorization": "Bearer wake-token"]
            },
            outboundSenderOverride: { await recorder.record($0) }
        )
        await client.setEventHandler { collector.append($0) }
        await client.setDormancyHandler { dormancyStates.append($0) }

        // Safe no-op while `.idle` (never connected).
        let wokeFromIdle = await client.wakeIfDormant()
        XCTAssertFalse(wokeFromIdle)
        let reconnectsFromIdle = await client.totalReconnectCount()
        XCTAssertEqual(reconnectsFromIdle, 0)

        // Connect and reach `.ready`.
        try await client.connect()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_1"}}"#)

        // Safe no-op while already `.ready`.
        let wokeFromReady = await client.wakeIfDormant()
        XCTAssertFalse(wokeFromReady)
        let reconnectsFromReady = await client.totalReconnectCount()
        XCTAssertEqual(reconnectsFromReady, 0)

        // Enter `.dormant` silently via idle timeout.
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle timeout"}}"#)
        await client.simulateTransportDropForTesting(reason: "Socket closed")
        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)
        XCTAssertEqual(dormancyStates.snapshot().last, true)

        // Proactively wake from `.dormant` WITHOUT feeding any speech PCM frames!
        let wokeFromDormant = await client.wakeIfDormant()
        XCTAssertTrue(wokeFromDormant)
        let wakingState = await client.currentHandshakeState()
        let reconnectsAfterWake = await client.totalReconnectCount()
        XCTAssertEqual(wakingState, .awaitingSessionCreated)
        XCTAssertEqual(reconnectsAfterWake, 1)
        XCTAssertEqual(dormancyStates.snapshot().last, false)

        // Calling wakeIfDormant() again while handshake is already in flight is an idempotent no-op.
        let duplicateWake = await client.wakeIfDormant()
        XCTAssertFalse(duplicateWake)
        let reconnectsAfterDuplicate = await client.totalReconnectCount()
        XCTAssertEqual(reconnectsAfterDuplicate, 1)

        // Complete server handshake -> returns cleanly to `.ready` with 0 speech frames sent.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_woken"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_woken"}}"#)
        let readyAgain = await client.currentHandshakeState()
        XCTAssertEqual(readyAgain, .ready)

        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertGreaterThanOrEqual(headerRefreshCount.value, 2, "Proactive wake must refresh auth headers")

        // After explicit disconnect(), wakeIfDormant() must NEVER reconnect.
        await client.disconnect()
        let wokeAfterDisconnect = await client.wakeIfDormant()
        XCTAssertFalse(wokeAfterDisconnect)
        let finalState = await client.currentHandshakeState()
        let finalReconnects = await client.totalReconnectCount()
        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(finalReconnects, 1)
    }

    func testKeepalivePingFiresWhileReadyIdleAndCancelsCleanlyOnDormantAndDisconnect() async throws {
        let pingCount = LockedCounter()
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 0.22,
                keepalivePingIntervalSeconds: 0.035
            ),
            outboundSenderOverride: { _ in },
            pingSenderOverride: {
                pingCount.increment()
            }
        )

        // Before `.ready`, keepalive loop is inactive.
        try await client.connect()
        let activeBeforeReady = await client.hasActiveKeepalivePingTaskForTesting()
        XCTAssertFalse(activeBeforeReady)

        // Reaching `.ready` starts periodic keepalive pings while idle.
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_ka_1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_ka_1"}}"#)
        let activeWhenReady = await client.hasActiveKeepalivePingTaskForTesting()
        XCTAssertTrue(activeWhenReady)

        try await Task.sleep(nanoseconds: 120_000_000)
        let pingsWhileReady = pingCount.value
        XCTAssertGreaterThanOrEqual(pingsWhileReady, 2, "Keepalive ping must fire periodically while .ready and idle")

        // Waiting past idleDormancySeconds (220ms) transitions into `.dormant` and cancels the keepalive task.
        var enteredDormant = false
        for _ in 0..<30 {
            if await client.currentHandshakeState() == .dormant {
                enteredDormant = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(enteredDormant, "Client must enter .dormant after idleDormancySeconds")
        let activeWhenDormant = await client.hasActiveKeepalivePingTaskForTesting()
        XCTAssertFalse(activeWhenDormant, "Keepalive ping task must be cancelled immediately on .dormant")

        let pingsAtDormant = pingCount.value
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(pingCount.value, pingsAtDormant, "No keepalive pings may fire while .dormant")

        // Waking via wakeIfDormant() back to `.ready` restarts keepalive pings cleanly.
        let woke = await client.wakeIfDormant()
        XCTAssertTrue(woke)
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_ka_2"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_ka_2"}}"#)
        let activeAfterWake = await client.hasActiveKeepalivePingTaskForTesting()
        XCTAssertTrue(activeAfterWake)

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(pingCount.value, pingsAtDormant, "Keepalive pings must resume after waking to .ready")

        // Explicit disconnect() cancels keepalive task immediately with zero post-disconnect pings.
        await client.disconnect()
        let activeAfterDisconnect = await client.hasActiveKeepalivePingTaskForTesting()
        XCTAssertFalse(activeAfterDisconnect, "Keepalive ping task must be cancelled immediately on disconnect()")

        let pingsAtDisconnect = pingCount.value
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(pingCount.value, pingsAtDisconnect, "No keepalive pings may fire after disconnect()")

        // Negative control: keepalivePingIntervalSeconds <= 0 disables keepalive task.
        let disabledPingCount = LockedCounter()
        let disabledClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                idleDormancySeconds: 0.0,
                keepalivePingIntervalSeconds: 0.0
            ),
            outboundSenderOverride: { _ in },
            pingSenderOverride: { disabledPingCount.increment() }
        )
        try await disabledClient.connect()
        await disabledClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_ka_off"}}"#)
        await disabledClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_ka_off"}}"#)
        let disabledActive = await disabledClient.hasActiveKeepalivePingTaskForTesting()
        XCTAssertFalse(disabledActive)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(disabledPingCount.value, 0)
        await disabledClient.disconnect()
    }

    func testIdleKeepalivePingFailureAndProactiveWakeFailureDegradeGracefullyToDormantWithoutFatalDisconnect() async throws {
        // 1. Idle keepalive ping failure degrades silently to `.dormant` without killing the main transport session.
        let collector = TranscriptionEventCollector()
        let dormancyStates = LockedArray<Bool>()
        let transportEvents = LockedArray<RealtimeEvent>()
        let shouldFailPing = LockedBool(true)
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0,
                keepalivePingIntervalSeconds: 0.03
            ),
            outboundSenderOverride: { _ in },
            pingSenderOverride: {
                if shouldFailPing.value {
                    throw URLError(.networkConnectionLost)
                }
            }
        )
        await client.setDormancyHandler { dormancyStates.append($0) }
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
            transcriptionClient: client,
            responsesClient: responses
        )
        await transport.setEventHandler { event in
            transportEvents.append(event)
        }

        try await transport.connect()
        try await transport.connectVoiceIfNeeded()
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_ka_fail"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_ka_fail"}}"#)
        let gen1 = await client.currentConnectionGeneration()
        let protocolGen1 = await (client as any AzureTranscriptionTransport).currentConnectionGeneration()
        XCTAssertEqual(gen1, 1)
        XCTAssertEqual(protocolGen1, gen1, "Existential protocol witness must return real connectionGeneration, not default 0")

        // Negative control: disconnectIfGeneration with wrong generation is a strict no-op (also via existential).
        await (client as any AzureTranscriptionTransport).disconnectIfGeneration(gen1 + 99)
        let stateAfterMismatchDisconnect = await client.currentHandshakeState()
        XCTAssertEqual(stateAfterMismatchDisconnect, .ready)

        // Wait for the 30ms idle keepalive ping to fail -> must enter `.dormant` silently.
        var enteredDormant = false
        for _ in 0..<40 {
            if await client.currentHandshakeState() == .dormant {
                enteredDormant = true
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(enteredDormant, "Idle keepalive_ping_failed must degrade gracefully into .dormant")
        let clientStillConnected = await client.connected()
        let keepaliveStillActive = await client.hasActiveKeepalivePingTaskForTesting()
        let mainTransportConnected = await transport.connected()
        XCTAssertTrue(clientStillConnected, "Logical transcription session remains connected during dormancy")
        XCTAssertFalse(keepaliveStillActive, "Keepalive task must be cancelled upon entering .dormant")
        XCTAssertTrue(mainTransportConnected, "Idle keepalive_ping_failed must NEVER tear down the main Responses session")
        XCTAssertEqual(dormancyStates.snapshot().last, true)
        XCTAssertFalse(transportEvents.snapshot().contains {
            if case .disconnected = $0 { return true }
            if case .error = $0 { return true }
            return false
        }, "Idle keepalive_ping_failed must NOT emit fatal .disconnected or .error")

        // Recovering via wakeIfDormant() restores `.ready` cleanly.
        shouldFailPing.set(false)
        let woke = await client.wakeIfDormant()
        XCTAssertTrue(woke)
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_ka_recovered"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_ka_recovered"}}"#)
        let recoveredState = await client.currentHandshakeState()
        XCTAssertEqual(recoveredState, .ready)
        await transport.disconnect()

        // 2. outboundSenderOverride proactive_wake failure while idle also degrades cleanly back to `.dormant`.
        let shouldFailHeaders = LockedBool(false)
        let wakeClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0
            ),
            headersOverride: {
                if shouldFailHeaders.value {
                    throw URLError(.notConnectedToInternet)
                }
                return ["Authorization": "Bearer ok"]
            },
            outboundSenderOverride: { _ in }
        )
        await wakeClient.setEventHandler { collector.append($0) }
        try await wakeClient.connect()
        await wakeClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"pw_parity_1"}}"#)
        await wakeClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"pw_parity_1"}}"#)
        await wakeClient.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle"}}"#)
        let stateBeforeFailedWake = await wakeClient.currentHandshakeState()
        XCTAssertEqual(stateBeforeFailedWake, .dormant)

        shouldFailHeaders.set(true)
        let initiated = await wakeClient.wakeIfDormant()
        XCTAssertTrue(initiated)
        var returnedToDormant = false
        for _ in 0..<40 {
            if await wakeClient.currentHandshakeState() == .dormant {
                returnedToDormant = true
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(returnedToDormant, "Failed proactive_wake while idle must return gracefully to .dormant")
        XCTAssertFalse(collector.events.contains {
            if case .disconnected = $0 { return true }
            if case .error = $0 { return true }
            return false
        }, "Failed proactive_wake while idle must NOT emit .disconnected or .error")

        // Subsequent wake after network recovers succeeds cleanly.
        shouldFailHeaders.set(false)
        let secondWake = await wakeClient.wakeIfDormant()
        XCTAssertTrue(secondWake)
        await wakeClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"pw_parity_2"}}"#)
        await wakeClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"pw_parity_2"}}"#)
        let finalWakeState = await wakeClient.currentHandshakeState()
        XCTAssertEqual(finalWakeState, .ready)
        await wakeClient.disconnect()
    }

    func testManualCommitUncommittedAudioDoesNotDegradeToDormantAndWakeIfDormantPreservesMidWakePreRoll() async throws {
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])

        // 1. In `.manualCommit` mode with already-sent uncommitted audio, keepalive ping failure must NOT
        //    silently degrade into `.dormant` (which would drop uncommitted manual audio); it must trigger drop/reconnect.
        let pingGateEntered = LockedBool(false)
        actor PingGate {
            private var entered = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var released = false
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }
            func enterAndHold() async {
                entered = true
                let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
                if released { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
            func release() {
                released = true
                let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
            }
        }
        let pingGate = PingGate()
        let manualClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                turnDetectionMode: .manualCommit,
                idleDormancySeconds: 0.08,
                keepalivePingIntervalSeconds: 0.025
            ),
            outboundSenderOverride: { _ in },
            pingSenderOverride: {
                pingGateEntered.set(true)
                await pingGate.enterAndHold()
                throw URLError(.networkConnectionLost)
            },
            reconnectBackoffSeconds: [0.01]
        )
        try await manualClient.connect()
        let manualGen1 = await manualClient.currentConnectionGeneration()
        await manualClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"man_1"}}"#, connectionGeneration: manualGen1)
        await manualClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"man_1"}}"#, connectionGeneration: manualGen1)

        // Wait for keepalive ping to enter flight while idle, then stream uncommitted manual audio BEFORE ping fails.
        await pingGate.waitUntilEntered()
        XCTAssertTrue(pingGateEntered.value)
        await manualClient.appendAudioPCM16(makePCM16Chunk(durationMs: 100, amplitude: 0.20))

        // Confirm local idle dormancy timer did NOT close uncommitted manual audio either.
        try await Task.sleep(nanoseconds: 100_000_000)
        let stateBeforePingFail = await manualClient.currentHandshakeState()
        XCTAssertEqual(stateBeforePingFail, .ready, "Uncommitted manual audio must not enter local idle dormancy")

        // Now fail the in-flight keepalive ping -> MUST trigger transport drop/reconnect (NOT `.dormant`).
        await pingGate.release()
        var reconnectedGen = manualGen1
        var stateAfterFail: AzureTranscriptionClient.HandshakeState = .ready
        for _ in 0..<40 {
            reconnectedGen = await manualClient.currentConnectionGeneration()
            stateAfterFail = await manualClient.currentHandshakeState()
            if reconnectedGen > manualGen1 && stateAfterFail == .awaitingSessionCreated { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertNotEqual(stateAfterFail, .dormant, "Manual-commit with uncommitted audio must NOT degrade to .dormant on ping failure")
        XCTAssertGreaterThan(reconnectedGen, manualGen1, "Manual-commit ping failure with uncommitted audio must trigger reconnect")
        await manualClient.disconnect()

        // 2. `wakeIfDormant()` in `.serverVAD` preserves dormant + low-energy mid-wake pre-roll when speech starts during wake!
        let serverRecorder = TranscriptionOutboundRecorder()
        let serverClient = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .azureSpeechStreaming,
                turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200),
                vadConfiguration: .init(
                    sampleRate: 24_000,
                    speechStartThreshold: 0.05,
                    silenceDurationMs: 200,
                    minSpeechMs: 100,
                    maxTurnSeconds: 10.0,
                    preRollChunks: 2
                ),
                idleDormancySeconds: 300.0
            ),
            outboundSenderOverride: { await serverRecorder.record($0) },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false
        )
        try await serverClient.connect()
        await serverClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sv_1"}}"#)
        await serverClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sv_1"}}"#)
        await serverClient.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle"}}"#)

        let baselinePayloads = await serverRecorder.count()
        let dormantPre = makeTaggedSilenceChunk(tag: 10)
        let midWakeLowEnergy = makeTaggedSilenceChunk(tag: 11)
        let midWakeSpeech = makePCM16Chunk(durationMs: 100, amplitude: 0.25)
        let midWakeTail = makePCM16Chunk(durationMs: 100, amplitude: 0.20)

        // Roll dormant pre-roll frame, initiate proactive wake, then feed low-energy + speech frames during wake!
        await serverClient.appendAudioPCM16(dormantPre)
        let wokeServer = await serverClient.wakeIfDormant()
        XCTAssertTrue(wokeServer)
        await serverClient.appendAudioPCM16(midWakeLowEnergy)
        await serverClient.appendAudioPCM16(midWakeSpeech)
        await serverClient.appendAudioPCM16(midWakeTail)

        await serverClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sv_2"}}"#)
        await serverClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sv_2"}}"#)

        let svPayloads = Array((await serverRecorder.decodedPayloads()).dropFirst(baselinePayloads))
        let svAudioB64 = svPayloads
            .filter { ($0["type"] as? String) == "input_audio_buffer.append" }
            .compactMap { $0["audio"] as? String }
        XCTAssertEqual(
            svAudioB64,
            [
                dormantPre.base64EncodedString(),
                midWakeLowEnergy.base64EncodedString(),
                midWakeSpeech.base64EncodedString(),
                midWakeTail.base64EncodedString()
            ],
            "wakeIfDormant() in serverVAD mode must preserve dormant + low-energy mid-wake pre-roll before speech"
        )
        await serverClient.disconnect()
    }

    func testTranscriptionConnectedEmitsHandshakeStageBreakdownTelemetryAndBufferedPCMStats() async throws {
        final class StepClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: TimeInterval

            init(_ start: TimeInterval = 100.0) {
                self.current = start
            }

            func now() -> TimeInterval {
                lock.lock()
                defer { lock.unlock() }
                return current
            }

            func advance(ms: Double) {
                lock.lock()
                current += ms / 1000.0
                lock.unlock()
            }
        }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-asr-handshake-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let clock = StepClock(500.0)
        let cfg = EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://res.cognitiveservices.azure.com"])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        let client = AzureTranscriptionClient(
            config: cfg,
            configuration: AzureTranscriptionConfiguration(
                model: .streamingASR,
                sampleRate: 24_000,
                turnDetectionMode: .clientEnergyVAD,
                idleDormancySeconds: 300.0
            ),
            headersOverride: {
                // Simulate 125.0 ms auth token acquisition.
                clock.advance(ms: 125.0)
                return ["Authorization": "Bearer test-stage-token"]
            },
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false,
            telemetry: telemetry,
            nowProvider: { clock.now() }
        )

        // 1. Cold-start handshake via `voice_resume` with 3x40ms PCM chunks buffered during handshake.
        try await client.connect(trigger: "voice_resume")

        // 200ms into WS open, first 40ms PCM chunk arrives; 40ms later second arrives; 40ms later third arrives.
        clock.advance(ms: 200.0)
        let chunk40ms = Data(repeating: 0x01, count: 960 * 2) // 40ms @ 24kHz mono PCM16
        await client.appendAudioPCM16(chunk40ms) // age at session.updated = 40 + 40 + 170 + 180 = 430ms
        clock.advance(ms: 40.0)
        await client.appendAudioPCM16(chunk40ms)
        clock.advance(ms: 40.0)
        await client.appendAudioPCM16(chunk40ms)

        // Total ws_open_ms = 200 + 40 + 40 + 170 = 450.0 ms
        clock.advance(ms: 170.0)
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"stage_1"}}"#)

        // session.update -> session.updated takes 180.0 ms
        clock.advance(ms: 180.0)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"stage_1"}}"#)

        let rawFirstSnapshot = await client.lastHandshakeTelemetry()
        let firstSnapshot = try XCTUnwrap(rawFirstSnapshot)
        XCTAssertEqual(firstSnapshot.connectTrigger, "voice_resume")
        XCTAssertEqual(firstSnapshot.authMs, 125.0, accuracy: 0.1)
        XCTAssertEqual(firstSnapshot.wsOpenMs, 450.0, accuracy: 0.1)
        XCTAssertEqual(firstSnapshot.sessionUpdatedMs, 180.0, accuracy: 0.1)
        XCTAssertEqual(firstSnapshot.bufferedPcmMs, 120.0, accuracy: 0.1)
        XCTAssertEqual(firstSnapshot.oldestPcmAgeMs, 430.0, accuracy: 0.1)
        XCTAssertEqual(firstSnapshot.connectionGeneration, 1)

        // 2. Enter .dormant and wake proactively with 0 buffered PCM -> buffered_pcm_ms == 0, oldest_pcm_age_ms == 0.
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout","message":"Idle"}}"#)
        let woke = await client.wakeIfDormant(trigger: "proactive_wake")
        XCTAssertTrue(woke)
        try await Task.sleep(nanoseconds: 25_000_000) // allow async headersOverride task in override mode to finish
        clock.advance(ms: 90.0)
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"stage_2"}}"#)
        clock.advance(ms: 60.0)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"stage_2"}}"#)

        let rawSecondSnapshot = await client.lastHandshakeTelemetry()
        let secondSnapshot = try XCTUnwrap(rawSecondSnapshot)
        XCTAssertEqual(secondSnapshot.connectTrigger, "proactive_wake")
        XCTAssertEqual(secondSnapshot.authMs, 125.0, accuracy: 0.1)
        XCTAssertEqual(secondSnapshot.wsOpenMs, 90.0, accuracy: 0.1)
        XCTAssertEqual(secondSnapshot.sessionUpdatedMs, 60.0, accuracy: 0.1)
        XCTAssertEqual(secondSnapshot.bufferedPcmMs, 0.0, accuracy: 0.1)
        XCTAssertEqual(secondSnapshot.oldestPcmAgeMs, 0.0, accuracy: 0.1)
        XCTAssertEqual(secondSnapshot.connectionGeneration, 2)

        telemetry.flush()
        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        let connectedRecords: [[String: Any]] = raw
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["name"] as? String) == "transcription.connected" else { return nil }
                return obj
            }

        XCTAssertEqual(connectedRecords.count, 2)
        XCTAssertEqual(connectedRecords[0]["connect_trigger"] as? String, "voice_resume")
        XCTAssertEqual(connectedRecords[0]["auth_ms"] as? Double ?? -1, 125.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[0]["ws_open_ms"] as? Double ?? -1, 450.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[0]["session_updated_ms"] as? Double ?? -1, 180.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[0]["buffered_pcm_ms"] as? Double ?? -1, 120.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[0]["oldest_pcm_age_ms"] as? Double ?? -1, 430.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[0]["connection_generation"] as? Int, 1)

        XCTAssertEqual(connectedRecords[1]["connect_trigger"] as? String, "proactive_wake")
        XCTAssertEqual(connectedRecords[1]["buffered_pcm_ms"] as? Double ?? -1, 0.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[1]["oldest_pcm_age_ms"] as? Double ?? -1, 0.0, accuracy: 0.1)
        XCTAssertEqual(connectedRecords[1]["connection_generation"] as? Int, 2)

        await client.disconnect()
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool

    init(_ value: Bool) {
        self._value = value
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        _value = newValue
        lock.unlock()
    }
}

private final class LockedArray<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ value: T) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    func snapshot() -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
}

