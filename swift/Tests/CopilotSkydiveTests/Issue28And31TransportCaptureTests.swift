import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor RecordedTerraRequests {
    private(set) var bodies: [[String: Any]] = []
    private var scripts: [[String]]

    init(scripts: [[String]] = []) {
        self.scripts = scripts
    }

    func record(_ request: URLRequest) -> TerraHTTPStreamResponse {
        if let data = request.httpBody,
           let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
            bodies.append(obj)
        }
        let chunks = scripts.isEmpty ? [] : scripts.removeFirst()
        let stream = AsyncThrowingStream<Data, Error> { cont in
            for chunk in chunks {
                cont.yield(Data(chunk.utf8))
            }
            cont.finish()
        }
        return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
    }

    func count() -> Int { bodies.count }
    func allBodies() -> [[String: Any]] { bodies }
}

private actor CountingTranscriptionMock: AzureTranscriptionTransport {
    private var handler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    private(set) var isConnected = false
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var receivedChunks: [Data] = []

    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {
        connectCount += 1
        isConnected = true
        handler?(.connected(model: "mai-transcribe-2-streaming"))
    }

    func disconnect() async {
        disconnectCount += 1
        isConnected = false
    }

    func connected() async -> Bool { isConnected }

    func appendAudioPCM16(_ pcmData: Data) async {
        receivedChunks.append(pcmData)
    }

    func commitAudioBuffer() async throws {}
    func clearAudioBuffer() async throws {}
}

private actor CancelSignalProbe {
    private var sawDelta = false
    private var deltaWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminated = false
    private var termWaiters: [CheckedContinuation<Void, Never>] = []

    func markDelta() {
        sawDelta = true
        let w = deltaWaiters
        deltaWaiters.removeAll()
        w.forEach { $0.resume() }
    }

    func waitForDelta() async {
        if sawDelta { return }
        await withCheckedContinuation { cont in
            deltaWaiters.append(cont)
        }
    }

    func markTerminated() {
        terminated = true
        let w = termWaiters
        termWaiters.removeAll()
        w.forEach { $0.resume() }
    }

    func waitForTermination() async {
        if terminated { return }
        await withCheckedContinuation { cont in
            termWaiters.append(cont)
        }
    }
}

final class Issue28And31TransportCaptureTests: XCTestCase {

    // MARK: - Helpers

    private func makeSolidImage(width: Int, height: Int, r: UInt8 = 120, g: UInt8 = 160, b: UInt8 = 210) throws -> CGImage {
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

    private func decodeImageDimensions(fromJPEG data: Data) throws -> (width: Int, height: Int) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        return (img.width, img.height)
    }

    private func sseCompleted(responseID: String, text: String) -> [String] {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return [
            """
            event: response.created
            data: {"type":"response.created","response":{"id":"\(responseID)"}}

            event: response.output_text.done
            data: {"type":"response.output_text.done","text":"\(escaped)"}

            event: response.completed
            data: {"type":"response.completed","response":{"id":"\(responseID)","status":"completed","usage":{"input_tokens":820,"output_tokens":12}}}

            """
        ]
    }

    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        pollNs: UInt64 = 15_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollNs)
        }
        return await condition()
    }

    // MARK: - Issue #28: Immediate Voice Transcription Disconnect on stopVoiceSession()

    @MainActor
    func testStopVoiceSessionDisconnectsTranscriptionImmediatelyWhilePreservingResponsesHistoryAndRestart() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "60"
        ])
        let mockSTT = CountingTranscriptionMock()
        let recorder = RecordedTerraRequests(scripts: [
            sseCompleted(responseID: "resp_voice_t1", text: "好的"),
            sseCompleted(responseID: "resp_text_t2", text: "继续处理")
        ])
        let responses = TerraResponsesClient(
            config: cfg,
            model: cfg.terraModel,
            instructions: TerraVoiceDirectTransport.makeSystemInstructions(config: cfg),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.record(req) }
        )
        let transport = TerraVoiceDirectTransport(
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

        // Start voice session and stream one PCM chunk so transcription connects lazily.
        session.startVoiceSession()
        let voiceStarted = await waitUntil {
            await transport.connected() && state.isVoiceActive && state.statusText == "正在聆听…"
        }
        XCTAssertTrue(voiceStarted)

        await transport.appendAudioPCM16(Data(repeating: 0x11, count: 960))
        let sttConnected = await transport.isVoiceTranscriptionConnected()
        XCTAssertTrue(sttConnected, "Streaming PCM audio must connect transcription transport")
        let initialConnects = await mockSTT.connectCount
        XCTAssertEqual(initialConnects, 1)

        // Establish a completed Responses turn (creating a server prompt-cache chain).
        try await transport.sendUserText("第一个请求", attachedJPEG: nil, triggerResponse: true)
        let ridBeforeStop = await responses.currentServerResponseID()
        let syncedBeforeStop = await responses.currentSyncedItemCount()
        XCTAssertEqual(ridBeforeStop, "resp_voice_t1")
        XCTAssertEqual(syncedBeforeStop, 2)

        // Stop voice session -> transcription must disconnect IMMEDIATELY without touching Responses.
        session.stopVoiceSession()
        let sttDisconnected = await waitUntil {
            let voiceFlag = await transport.isVoiceTranscriptionConnected()
            let mockConn = await mockSTT.connected()
            return !voiceFlag && !mockConn
        }
        XCTAssertTrue(sttDisconnected, "stopVoiceSession() must disconnect transcriptionClient immediately")
        let disconnectCount = await mockSTT.disconnectCount
        XCTAssertEqual(disconnectCount, 1)

        let stillConnectedToResponses = await transport.connected()
        XCTAssertTrue(stillConnectedToResponses, "stopVoiceSession() must keep Responses transport connected")
        let ridAfterStop = await responses.currentServerResponseID()
        let syncedAfterStop = await responses.currentSyncedItemCount()
        XCTAssertEqual(ridAfterStop, "resp_voice_t1", "Responses previous_response_id must survive stopVoiceSession()")
        XCTAssertEqual(syncedAfterStop, 2, "Responses syncedItemCount must survive stopVoiceSession()")

        // Subsequent text prompt continues on the exact same Responses chain.
        try await transport.sendUserText("第二个文本请求", attachedJPEG: nil, triggerResponse: true)
        let bodies = await recorder.allBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_voice_t1")

        // Re-enabling voice reconnects transcription cleanly.
        await transport.appendAudioPCM16(Data(repeating: 0x22, count: 960))
        let sttReconnected = await transport.isVoiceTranscriptionConnected()
        let finalConnects = await mockSTT.connectCount
        XCTAssertTrue(sttReconnected, "Re-enabling voice must reconnect transcription cleanly")
        XCTAssertEqual(finalConnects, 2)
    }

    func testStopVoiceTranscriptionImmediatelyClosesRealAzureTranscriptionClientWithoutDormancy() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "60"
        ])
        let stt = AzureTranscriptionClient(
            config: cfg,
            configuration: TerraVoiceDirectTransport.makeTranscriptionConfiguration(config: cfg),
            headersOverride: { ["api-key": "test-key"] },
            outboundSenderOverride: { _ in },
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false)
        )
        let responses = TerraResponsesClient(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: stt,
            responsesClient: responses
        )

        try await transport.connect()
        try await transport.connectVoiceIfNeeded()
        // Complete GA v1 handshake so idle dormancy timer is armed.
        await stt.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_1"}}"#)
        await stt.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_1"}}"#)
        let readyBefore = await stt.currentHandshakeState()
        XCTAssertEqual(readyBefore, .ready)

        await transport.stopVoiceTranscription()

        let stateAfter = await stt.currentHandshakeState()
        let connectedAfter = await stt.connected()
        let voiceFlagAfter = await transport.isVoiceTranscriptionConnected()
        let responsesConnectedAfter = await transport.connected()
        XCTAssertEqual(stateAfter, .idle, "Real AzureTranscriptionClient must transition directly to .idle, not linger or wait for dormancy")
        XCTAssertFalse(connectedAfter)
        XCTAssertFalse(voiceFlagAfter)
        XCTAssertTrue(responsesConnectedAfter)

        // Voice restart reconnects cleanly after stopVoiceTranscription().
        try await transport.connectVoiceIfNeeded()
        let stateRestarted = await stt.currentHandshakeState()
        XCTAssertEqual(stateRestarted, .awaitingSessionCreated)
    }

    // MARK: - Issue #31: Safe Orphan-Image Rollback Preserving Prompt Cache Chain

    func testCancelInFlightTurnRollsBackOrphanUserImageAndPreservesPromptCacheChain() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let probe = CancelSignalProbe()
        let recorded = RecordedTerraRequests()

        let client = TerraResponsesClient(
            config: cfg,
            instructions: "SYSTEM_ORPHAN_ROLLBACK",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                _ = await recorded.record(request)
                let idx = await recorded.count()
                switch idx {
                case 1:
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_t1"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"press down"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_t1","status":"completed","usage":{"input_tokens":814,"output_tokens":8}}}

                    """
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    })
                case 2:
                    // Stall mid-stream after emitting partial text so we can cancel before response.completed.
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { cont in
                        cont.onTermination = { _ in
                            Task { await probe.markTerminated() }
                        }
                        let partial = """
                        event: response.created
                        data: {"type":"response.created","response":{"id":"resp_t2_aborted"}}

                        event: response.output_text.delta
                        data: {"type":"response.output_text.delta","delta":"press left"}

                        event: response.output_text.done
                        data: {"type":"response.output_text.done","text":"press left"}

                        """
                        cont.yield(Data(partial.utf8))
                    })
                default:
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_t3"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"press right"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_t3","status":"completed","usage":{"input_tokens":1600,"output_tokens":8}}}

                    """
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    })
                }
            }
        )

        await client.setEventHandler { event in
            if case .assistantTextDelta = event {
                Task { await probe.markDelta() }
            }
        }

        let shot1 = Data("FRAME_ONE_BYTES".utf8)
        let shot2Aborted = Data("FRAME_TWO_ABORTED_ORPHAN".utf8)
        let shot3Fresh = Data("FRAME_THREE_REPLACEMENT".utf8)

        // Turn 1 completes cleanly.
        try await client.sendUserText("Turn 1", attachedJPEG: shot1, triggerResponse: true)
        let rid1 = await client.currentServerResponseID()
        let synced1 = await client.currentSyncedItemCount()
        XCTAssertEqual(rid1, "resp_t1")
        XCTAssertEqual(synced1, 2)

        // Turn 2 sends shot2Aborted and gets cancelled mid-flight before completion.
        let turn2Task = Task {
            try await client.sendUserText("Turn 2 aborted", attachedJPEG: shot2Aborted, triggerResponse: true)
        }
        await probe.waitForDelta()
        try await Task.sleep(nanoseconds: 25_000_000)
        await client.cancelResponse()
        await probe.waitForTermination()
        try await turn2Task.value

        // Verify Turn 2's orphan user turn + shot2Aborted + partial assistant text were all rolled back
        // while Turn 1's server chain stayed completely intact.
        let ridAfterCancel = await client.currentServerResponseID()
        let syncedAfterCancel = await client.currentSyncedItemCount()
        let snapAfterCancel = await client.conversationSnapshot()
        XCTAssertEqual(ridAfterCancel, "resp_t1", "Prompt Cache previous_response_id must NOT be busted on cancel")
        XCTAssertEqual(syncedAfterCancel, 2, "syncedItemCount must stay at Turn 1's synced boundary")
        XCTAssertEqual(snapAfterCancel.items.count, 2, "Aborted Turn 2 user+image and partial assistant items must be rolled back")
        XCTAssertEqual(snapAfterCancel.retainedScreenshotCount, 1, "Only Turn 1's screenshot should remain retained")

        // Turn 3 sends shot3Fresh -> must chain onto resp_t1 with ONLY 1 fresh image (NOT 2).
        try await client.sendUserText("Turn 3 replacement", attachedJPEG: shot3Fresh, triggerResponse: true)

        let bodies = await recorded.allBodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies[2]["previous_response_id"] as? String, "resp_t1")
        let turn3Input = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
        XCTAssertEqual(turn3Input.count, 1, "Turn 3 delta must contain ONLY Turn 3 user message (no orphan Turn 2)")
        let turn3JSON = String(
            data: try JSONSerialization.data(withJSONObject: turn3Input, options: [.withoutEscapingSlashes]),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(turn3JSON.contains(shot3Fresh.base64EncodedString()), "Turn 3 must include its fresh screenshot")
        XCTAssertFalse(turn3JSON.contains(shot2Aborted.base64EncodedString()), "Turn 3 must NOT re-prefill aborted Turn 2's orphan screenshot")
        XCTAssertFalse(turn3JSON.contains(shot1.base64EncodedString()), "Turn 3 must NOT re-send Turn 1's cached screenshot")
        XCTAssertFalse(turn3JSON.contains("Turn 2 aborted"))
    }

    func testCancelAfterSetInstructionsRollsBackOnlyAbortedTurnPreservingCommittedHistory() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let probe = CancelSignalProbe()
        let recorded = RecordedTerraRequests()

        let client = TerraResponsesClient(
            config: cfg,
            instructions: "SYSTEM_V1",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                _ = await recorded.record(request)
                let idx = await recorded.count()
                if idx == 1 {
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_v1"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"done_v1"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_v1","status":"completed","usage":{"input_tokens":500,"output_tokens":6}}}

                    """
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    })
                }
                return TerraHTTPStreamResponse(statusCode: 200, chunks: AsyncThrowingStream { cont in
                    cont.onTermination = { _ in Task { await probe.markTerminated() } }
                    cont.yield(Data("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"abort\"}\n\n".utf8))
                })
            }
        )
        await client.setEventHandler { ev in
            if case .assistantTextDelta = ev { Task { await probe.markDelta() } }
        }

        let shot1 = Data("HISTORY_SHOT_1".utf8)
        let shot2 = Data("ABORTED_SHOT_2".utf8)
        try await client.sendUserText("History turn 1", attachedJPEG: shot1, triggerResponse: true)

        // Updating instructions clears server chain (`syncedItemCount == 0`), but Turn 1 is already committed history.
        await client.setInstructions("SYSTEM_V2")
        let syncedAfterInstr = await client.currentSyncedItemCount()
        XCTAssertEqual(syncedAfterInstr, 0)

        let abortedTask = Task {
            try await client.sendUserText("Aborted after instructions", attachedJPEG: shot2, triggerResponse: true)
        }
        await probe.waitForDelta()
        abortedTask.cancel()
        await probe.waitForTermination()
        try await abortedTask.value

        let snap = await client.conversationSnapshot()
        XCTAssertEqual(snap.items.count, 2, "Must preserve Turn 1 committed history while rolling back only aborted Turn 2")
        XCTAssertEqual(snap.retainedScreenshotCount, 1)
        let json = String(data: try JSONSerialization.data(withJSONObject: snap.serializedInput(), options: [.withoutEscapingSlashes]), encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains(shot1.base64EncodedString()))
        XCTAssertFalse(json.contains(shot2.base64EncodedString()))
    }

    // MARK: - Issue #31: Single JPEG Encode Path

    @MainActor
    func testSingleJPEGEncodeSkipsIntermediateEncodeWhenComposingMultiDisplayFrame() async throws {
        let rawCG = try makeSolidImage(width: 1920, height: 1080, r: 40, g: 120, b: 200)
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        // Direct ScreenCaptureManager helper skips JPEG encoding cleanly when encodeJPEG == false.
        let unencoded = try ScreenCaptureManager.shared.buildCapturedFrame(
            rawImage: rawCG,
            displayID: 1,
            bounds: bounds,
            backingScale: 2.0,
            maxWidth: 1056,
            encodeJPEG: false,
            captureWindowContext: false
        )
        XCTAssertTrue(unencoded.jpegData.isEmpty, "encodeJPEG: false must skip intermediate JPEG encoding")
        XCTAssertEqual(unencoded.cgImage.width, 1056)
        XCTAssertEqual(unencoded.cgImage.height, 594)
        XCTAssertEqual(unencoded.geometry.imageWidth, 1056)
        XCTAssertEqual(unencoded.geometry.imageHeight, 594)
        XCTAssertEqual(unencoded.thumbnail.count, 640)

        // Multi-display composition in DesktopSession produces a valid composite JPEG from a zero-JPEG raw frame.
        let cfg = EnvConfig(values: [:])
        let state = AppState()
        let transport = TerraResponsesClient(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in unencoded })
        )
        session.onlineDisplaysProvider = {
            [
                DisplayDescriptor(displayID: 1, bounds: bounds, backingScaleFactor: 2.0, isMain: true, name: "Main"),
                DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080), backingScaleFactor: 2.0, isMain: false, name: "Secondary")
            ]
        }

        let composedOpt = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        let composed = try XCTUnwrap(composedOpt)
        XCTAssertFalse(composed.jpegData.isEmpty, "MultiDisplayComposition must encode the final composite JPEG once")
        let dims = try decodeImageDimensions(fromJPEG: composed.jpegData)
        XCTAssertEqual(dims.width, 1056)
        XCTAssertEqual(dims.height, 594 + 8 + 112)
        XCTAssertEqual(composed.geometry.imageWidth, 1056)
        XCTAssertEqual(composed.geometry.imageHeight, 594)
        XCTAssertTrue(session.lastMultiDisplayLayout?.isMultiDisplay == true)
    }

    // MARK: - Issue #31: Continuation Multi-Display Strip Gating & Prompt Cache Stability

    func testContinuationMultiDisplayStripGatingPolicy() {
        // Rapid single-display continuations 1..5 omit the 120px strip.
        for turn in 1...5 {
            XCTAssertFalse(
                DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                    completedModelTurns: turn,
                    isPeekingDisplay: false,
                    holdingDisplaySwitchFrames: false,
                    hasPendingDisplayNotice: false
                ),
                "Continuation turn \(turn) on same display should omit bottom strip"
            )
        }
        // Periodic refresh every 6th model turn re-includes the strip.
        XCTAssertTrue(
            DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: 6,
                isPeekingDisplay: false,
                holdingDisplaySwitchFrames: false,
                hasPendingDisplayNotice: false
            )
        )
        XCTAssertTrue(
            DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: 12,
                isPeekingDisplay: false,
                holdingDisplaySwitchFrames: false,
                hasPendingDisplayNotice: false
            )
        )
        // Display peek / switch / pending notice always includes the strip immediately.
        XCTAssertTrue(
            DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: 2,
                isPeekingDisplay: true,
                holdingDisplaySwitchFrames: false,
                hasPendingDisplayNotice: false
            )
        )
        XCTAssertTrue(
            DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: 2,
                isPeekingDisplay: false,
                holdingDisplaySwitchFrames: true,
                hasPendingDisplayNotice: false
            )
        )
        XCTAssertTrue(
            DesktopSession.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: 2,
                isPeekingDisplay: false,
                holdingDisplaySwitchFrames: false,
                hasPendingDisplayNotice: true
            )
        )
    }

    @MainActor
    func testContinuationStripGatingOmitsStripWithoutBustingPromptCacheChain() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let recorder = RecordedTerraRequests(scripts: [
            sseCompleted(responseID: "resp_strip_t1", text: "press down"),
            sseCompleted(responseID: "resp_strip_t2", text: "已完成一步")
        ])
        let responses = TerraResponsesClient(
            config: cfg,
            model: cfg.terraModel,
            instructions: TerraVoiceDirectTransport.makeSystemInstructions(config: cfg),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { req in await recorder.record(req) }
        )
        let mockSTT = CountingTranscriptionMock()
        let transport = TerraVoiceDirectTransport(
            config: cfg,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            transcriptionClient: mockSTT,
            responsesClient: responses
        )

        let rawCG = try makeSolidImage(width: 1056, height: 594, r: 80, g: 140, b: 190)
        let bounds1 = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let bounds2 = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let primaryFrame = try ScreenCaptureManager.shared.buildCapturedFrame(
            rawImage: rawCG,
            displayID: 1,
            bounds: bounds1,
            backingScale: 2.0,
            maxWidth: 1056,
            encodeJPEG: true,
            captureWindowContext: false
        )

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrameWithWidth: { _, width in
                    XCTAssertEqual(width, 1056, "Session must consistently pass config.captureMaxWidth")
                    return primaryFrame
                },
                pressKeysAction: { _, _ in true },
                postActionSleep: { _ in }
            )
        )
        session.onlineDisplaysProvider = {
            [
                DisplayDescriptor(displayID: 1, bounds: bounds1, backingScaleFactor: 2.0, isMain: true, name: "Main"),
                DisplayDescriptor(displayID: 2, bounds: bounds2, backingScaleFactor: 2.0, isMain: false, name: "Secondary")
            ]
        }

        // Trigger initial user turn (Turn 1 includes strip -> executes `press down` -> continuation Turn 2 omits strip).
        session.submitTextPrompt("玩一步 2048")
        let twoRequestsSent = await waitUntil(timeoutSeconds: 3.0) {
            await recorder.count() >= 2 && state.phase == .idle
        }
        XCTAssertTrue(twoRequestsSent, "Initial turn + continuation turn must both complete")

        let bodies = await recorder.allBodies()
        XCTAssertEqual(bodies.count, 2)

        // Extract attached JPEGs from Turn 1 and Turn 2 requests.
        func extractFirstJPEG(from body: [String: Any]) throws -> Data {
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            for item in input {
                if let content = item["content"] as? [[String: Any]] {
                    for part in content {
                        if (part["type"] as? String) == "input_image",
                           let url = part["image_url"] as? String,
                           let range = url.range(of: "base64,") {
                            let b64 = String(url[range.upperBound...])
                            return try XCTUnwrap(Data(base64Encoded: b64))
                        }
                    }
                }
            }
            XCTFail("Missing input_image in request payload")
            return Data()
        }

        let dimsTurn1 = try decodeImageDimensions(fromJPEG: try extractFirstJPEG(from: bodies[0]))
        let dimsTurn2 = try decodeImageDimensions(fromJPEG: try extractFirstJPEG(from: bodies[1]))

        XCTAssertEqual(dimsTurn1.width, 1056)
        XCTAssertEqual(dimsTurn1.height, 594 + 8 + 112, "Initial turn must include 120px multi-display strip")
        XCTAssertEqual(dimsTurn2.width, 1056)
        XCTAssertEqual(dimsTurn2.height, 594, "Rapid single-display continuation turn must omit bottom strip")

        // CRITICAL: Prompt Cache chain must NOT be busted when omitting the strip!
        XCTAssertEqual(
            bodies[1]["previous_response_id"] as? String,
            "resp_strip_t1",
            "Omitting bottom strip on continuation must NOT trigger setInstructions/resetServerChain"
        )
        XCTAssertEqual(
            bodies[0]["instructions"] as? String,
            bodies[1]["instructions"] as? String,
            "System instructions must remain byte-identical across strip ON -> OFF transitions"
        )
    }

    // MARK: - Issue #31: EnvConfig Data-Driven Vision Sizing & Detail

    func testEnvConfigCaptureMaxWidthAndImageDetailSettings() async throws {
        // Defaults align with Phase 0 Cell B sweet spot (1056px, detail: auto).
        let defaultCfg = EnvConfig(values: [:])
        XCTAssertEqual(defaultCfg.captureMaxWidth, 1056)
        XCTAssertEqual(defaultCfg.terraImageDetail, .auto)

        // Custom widths & clamping bounds [640, 1600].
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CAPTURE_MAX_WIDTH": "1280"]).captureMaxWidth, 1280)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CAPTURE_MAX_WIDTH": "1024"]).captureMaxWidth, 1024)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CAPTURE_MAX_WIDTH": "300"]).captureMaxWidth, 640)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CAPTURE_MAX_WIDTH": "4096"]).captureMaxWidth, 1600)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_CAPTURE_MAX_WIDTH": "not_a_number"]).captureMaxWidth, 1056)

        // Image detail parsing (`auto` | `low` | `high`).
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_IMAGE_DETAIL": "low"]).terraImageDetail, .low)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_IMAGE_DETAIL": " HIGH "]).terraImageDetail, .high)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_IMAGE_DETAIL": "auto"]).terraImageDetail, .auto)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_IMAGE_DETAIL": "invalid"]).terraImageDetail, .auto)

        // TerraResponsesClient honors SKYDIVE_IMAGE_DETAIL from EnvConfig in serialized payloads.
        let lowCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key",
            "SKYDIVE_IMAGE_DETAIL": "low"
        ])
        let client = TerraResponsesClient(
            config: lowCfg,
            telemetry: TelemetryLogger(config: lowCfg, enabledOverride: false)
        )
        try await client.sendUserText("inspect", attachedJPEG: Data("JPEG".utf8), triggerResponse: false)
        let payload = try await client.buildRequestPayload()
        let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
        let content = try XCTUnwrap(input[0]["content"] as? [[String: Any]])
        let imagePart = try XCTUnwrap(content.first(where: { ($0["type"] as? String) == "input_image" }))
        XCTAssertEqual(imagePart["detail"] as? String, "low")
    }
}
