import Foundation
import Security

public enum GptLiveError: LocalizedError, Sendable {
    case connectTimeout
    case serverError(String)
    case closedBeforeStart(String)

    public var errorDescription: String? {
        switch self {
        case .connectTimeout:
            return "GPT Live 会话启动超时（未收到 session.started）"
        case .serverError(let msg):
            return "GPT Live 服务端错误：\(msg)"
        case .closedBeforeStart(let reason):
            return "GPT Live 会话在启动前关闭：\(reason)"
        }
    }
}

/// Native Swift WebSocket client for Azure Foundry GPT Live (`copilot-skydive-live:2`:
/// `gpt-live-1.1` speech front-end + `gpt-6.1-terra` reasoning/vision back-end).
///
/// Protocol notes (verified live against Azure Foundry TIP):
/// - Endpoint: `wss://<host>/api/projects/<project>/agents/<agent>/endpoint/protocols/voice/live/sessions?api-version=v1`
/// - Headers: `Authorization: Bearer <entra_token>` (scope `https://ai.azure.com/.default`) + `Foundry-Features: VoiceAgents=V1Preview`
/// - TLS 1.2 cap: Azure TIP gateways may reject TLS 1.3 ClientHello, so `tlsMaximumSupportedProtocolVersion = .TLSv12`
///   is enabled by default for `*.services.ai.azure.com` (and configurable via `SKYDIVE_TLS_MAX_12`).
/// - Startup is service-owned: wait for `session.started` without sending `session.update` on open.
/// - Continuous audio clock: streams 24 kHz PCM16 via `session.input_audio.append` and sends 100 ms silence frames
///   while muted or in text mode to keep the server's audio clock alive.
public actor GptLiveClient: RealtimeTransport {
    /// Native `gpt-live` exposes 10 client events and does not support `conversation.item.delete`.
    /// Returning `false` activates L3 idle-only session compaction in `VisionBudgetController`.
    public nonisolated var supportsItemDelete: Bool { false }

    public static let silenceChunkBytes = 4800 // 100 ms @ 24 kHz mono PCM16
    public static let silenceChunkIntervalSeconds: TimeInterval = 0.1
    public static let realAudioSuppressionWindowSeconds: TimeInterval = 0.2
    public static let defaultTrailingSilenceSuppressionThreshold = 8
    public static let silenceChunkBase64: String = Data(count: silenceChunkBytes).base64EncodedString()

    private enum OutboundLane {
        case audioPCM(byteCount: Int)
        case controlAndSniper
        case lowRadar
    }

    private let config: EnvConfig
    private let auth: AuthProvider
    private let telemetry: TelemetryLogger?
    public let transportQueue: PriorityTransportQueue
    private let silenceHeartbeatEnabled: Bool
    private let trailingSilenceThreshold: Int
    private let outboundSenderOverride: (@Sendable (String) async throws -> Void)?

    private var urlSession: URLSession?
    private var ws: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var connectWaiter: CheckedContinuation<Void, Error>?

    private var onEvent: (@Sendable (RealtimeEvent) -> Void)?
    private var eventSeq: Int = 0
    private var sessionID: String?
    private var sessionStarted = false
    private var isOpen = false
    private var lastRealAudioSentAt: Date = .distantPast
    private var audioClockStartedAt: Date = .distantPast
    private var forwardedAudioMs: Double = 0
    private var consecutiveSilentOutputChunks: Int = 0

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        telemetry: TelemetryLogger? = nil,
        transportQueue: PriorityTransportQueue? = nil,
        silenceHeartbeatEnabled: Bool? = nil,
        trailingSilenceThreshold: Int = defaultTrailingSilenceSuppressionThreshold,
        outboundSenderOverride: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.telemetry = telemetry
        self.transportQueue = transportQueue ?? PriorityTransportQueue()
        self.silenceHeartbeatEnabled = silenceHeartbeatEnabled ?? config.gptLiveSilenceHeartbeatEnabled
        self.trailingSilenceThreshold = trailingSilenceThreshold
        self.outboundSenderOverride = outboundSenderOverride
    }

    public func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.onEvent = handler
    }

    public func connected() -> Bool {
        isOpen && sessionStarted
    }

    public func currentSessionID() -> String? {
        sessionID
    }

    public var isSessionStarted: Bool {
        sessionStarted
    }

    // MARK: - TLS & Request Builders

    /// Determines whether to cap TLS to 1.2 for this endpoint.
    /// Defaults to `true` for `*.services.ai.azure.com` (Azure Foundry TIP) unless overridden by `SKYDIVE_TLS_MAX_12`.
    public static func shouldUseTLSMax12(for url: URL, explicitOverride: Bool?) -> Bool {
        if let explicitOverride {
            return explicitOverride
        }
        guard let host = url.host?.lowercased() else { return false }
        return host == "services.ai.azure.com" || host.hasSuffix(".services.ai.azure.com")
    }

    public static func makeURLSessionConfiguration(
        for url: URL,
        explicitTLSMax12: Bool?
    ) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 30
        if shouldUseTLSMax12(for: url, explicitOverride: explicitTLSMax12) {
            cfg.tlsMaximumSupportedProtocolVersion = .TLSv12
        }
        return cfg
    }

    public static func buildWebSocketRequest(url: URL, headers: [String: String]) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    // MARK: - Lifecycle

    public func connect() async throws {
        disconnect()
        await transportQueue.cancelAllPending()

        let (url, headers) = try await auth.gptLiveTarget()
        let cfg = Self.makeURLSessionConfiguration(for: url, explicitTLSMax12: config.explicitTLSMax12)
        let req = Self.buildWebSocketRequest(url: url, headers: headers)

        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 32 * 1024 * 1024

        self.urlSession = session
        self.ws = task
        self.isOpen = true
        self.sessionStarted = false
        self.sessionID = nil
        self.consecutiveSilentOutputChunks = 0
        self.lastRealAudioSentAt = .distantPast
        self.audioClockStartedAt = .distantPast
        self.forwardedAudioMs = 0

        task.resume()
        startReceiveLoop(task: task)

        // GPT Live startup is service-owned: wait for `session.started` rather than sending `session.update`.
        try await waitForSessionStarted(timeoutSeconds: 20)
    }

    public func disconnect() {
        let wasOpen = isOpen
        isOpen = false
        sessionStarted = false

        heartbeatTask?.cancel()
        heartbeatTask = nil

        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil

        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: CancellationError())
        }

        receiveTask?.cancel()
        receiveTask = nil

        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil

        urlSession?.invalidateAndCancel()
        urlSession = nil

        let queue = transportQueue
        Task {
            await queue.cancelAllPending()
            await queue.setSessionBusy(responseInFlight: false, toolExecutionInFlight: false)
        }
        if wasOpen {
            telemetry?.logWSEvent(direction: "send", eventType: "ws.disconnect")
        }
    }

    // MARK: - Outbound Protocol Operations

    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty, ((ws != nil && sessionStarted) || outboundSenderOverride != nil) else { return }
        let now = Date()
        if audioClockStartedAt == .distantPast {
            audioClockStartedAt = now
        }
        lastRealAudioSentAt = now
        // 24 kHz mono PCM16 = 48 bytes per ms
        forwardedAudioMs += Double(pcmData.count) / 48.0
        try? await sendJSON([
            "type": "session.input_audio.append",
            "audio": pcmData.base64EncodedString(),
        ], lane: .audioPCM(byteCount: pcmData.count))
    }

    /// Emits an unscoped `session.commentary.append` event so `gpt-live-1.1` foreground speech
    /// receives lightweight L1 zero-image `[UI]` foreground radar awareness.
    public func sendContextHint(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await sendJSON([
            "type": "session.commentary.append",
            "event_id": nextEventID(),
            "content": trimmed,
        ], lane: .controlAndSniper)
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        var content: [[String: Any]] = [
            ["type": "input_text", "text": text]
        ]
        if let jpeg = attachedJPEG {
            content.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                "detail": VisionImageDetail.high.rawValue,
            ])
        }
        try await sendJSON([
            "type": "response.item.create",
            "event_id": nextEventID(),
            "item": [
                "type": "message",
                "role": "user",
                "content": content,
            ],
        ], lane: .controlAndSniper)
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        try await sendScreenAttachment(jpeg, caption: caption, detail: .high, triggerResponse: false)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {
        try await sendScreenAttachment(jpeg, caption: caption, detail: detail, triggerResponse: false)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, triggerResponse: Bool) async throws {
        try await sendScreenAttachment(jpeg, caption: caption, detail: .high, triggerResponse: triggerResponse)
    }

    public func sendScreenAttachment(
        _ jpeg: Data,
        caption: String,
        detail: VisionImageDetail,
        triggerResponse: Bool
    ) async throws {
        let content: [[String: Any]] = [
            ["type": "input_text", "text": caption],
            [
                "type": "input_image",
                "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                "detail": detail.rawValue,
            ],
        ]
        let lane: OutboundLane = (detail == .low && !triggerResponse) ? .lowRadar : .controlAndSniper
        try await sendJSON([
            "type": "response.item.create",
            "event_id": nextEventID(),
            "item": [
                "type": "message",
                "role": "user",
                "content": content,
            ],
        ], lane: lane)
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendToolOutput(
        callID: String,
        outputJSON: String,
        attachedJPEG: Data? = nil,
        triggerResponse: Bool = true
    ) async throws {
        let outputPayload: Any
        if let jpeg = attachedJPEG {
            outputPayload = [
                ["type": "input_text", "text": outputJSON],
                [
                    "type": "input_image",
                    "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                    "detail": VisionImageDetail.high.rawValue,
                ],
            ]
        } else {
            outputPayload = outputJSON
        }

        try await sendJSON([
            "type": "response.item.create",
            "event_id": nextEventID(),
            "item": [
                "type": "function_call_output",
                "call_id": callID,
                "output": outputPayload,
            ],
        ], lane: .controlAndSniper)

        if triggerResponse {
            try await createResponse()
        }
    }

    public func createResponse() async throws {
        try await sendJSON([
            "type": "response.create",
            "event_id": nextEventID(),
        ], lane: .controlAndSniper)
    }

    /// Native GPT Live handles barge-in interruption server-side and rejects `response.cancel`.
    /// Local audio playback is halted immediately via `AudioCaptureEngine.flushPlayback()`.
    public func cancelResponse() async {
        // Intentional no-op on GPT Live transport.
    }

    // MARK: - Testing Helpers

    /// Feeds a raw server JSON message directly through the inbound parser without needing a live socket.
    public func injectServerMessageForTesting(_ text: String) {
        handleMessage(text)
    }

    /// Runs a single silence-heartbeat check at a caller-supplied timestamp for deterministic unit tests.
    public func tickSilenceHeartbeatForTesting(now: Date = Date()) async {
        await tickSilenceHeartbeat(now: now)
    }

    // MARK: - Audio Clock Silence Heartbeat

    private func startSilenceHeartbeat() {
        heartbeatTask?.cancel()
        audioClockStartedAt = Date()
        forwardedAudioMs = 0
        guard silenceHeartbeatEnabled, outboundSenderOverride == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { break }
                await self?.tickSilenceHeartbeat(now: Date())
            }
        }
    }

    private func tickSilenceHeartbeat(now: Date) async {
        guard silenceHeartbeatEnabled else { return }
        guard ws != nil || outboundSenderOverride != nil else { return }
        guard sessionStarted || outboundSenderOverride != nil else { return }

        if now.timeIntervalSince(lastRealAudioSentAt) < Self.realAudioSuppressionWindowSeconds {
            return
        }
        if audioClockStartedAt == .distantPast {
            audioClockStartedAt = now.addingTimeInterval(-Self.silenceChunkIntervalSeconds)
        }
        // Only fill a real wall-clock gap: GPT Live rejects audio input that runs ahead of real time.
        let elapsedMs = now.timeIntervalSince(audioClockStartedAt) * 1000.0
        let chunkMs = Self.silenceChunkIntervalSeconds * 1000.0
        guard forwardedAudioMs + chunkMs <= elapsedMs else { return }
        forwardedAudioMs += chunkMs

        try? await sendJSON([
            "type": "session.input_audio.append",
            "audio": Self.silenceChunkBase64,
        ], lane: .audioPCM(byteCount: Self.silenceChunkBytes))
    }

    // MARK: - WebSocket Receive Loop & Startup Barrier

    private func waitForSessionStarted(timeoutSeconds: Double) async throws {
        if sessionStarted { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if self.sessionStarted {
                cont.resume()
                return
            }
            self.connectWaiter = cont
            self.connectTimeoutTask?.cancel()
            self.connectTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                await self?.failConnectIfPending(GptLiveError.connectTimeout)
            }
        }
    }

    private func resolveConnectIfPending() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume()
        }
    }

    private func failConnectIfPending(_ error: Error) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: error)
        }
    }

    private func startReceiveLoop(task: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        await self?.handleMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            await self?.handleMessage(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    if !Task.isCancelled {
                        await self?.handleReceiveFailure(error)
                    }
                    break
                }
            }
        }
    }

    private func handleReceiveFailure(_ error: Error) {
        let wasOpen = isOpen
        isOpen = false
        heartbeatTask?.cancel()
        heartbeatTask = nil
        failConnectIfPending(error)
        if wasOpen {
            emit(.disconnected(reason: error.localizedDescription))
        }
    }

    // MARK: - Inbound Protocol Parsing

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }

        switch type {
        case "session.started":
            if let sess = obj["session"] as? [String: Any], let id = sess["id"] as? String {
                sessionID = id
            } else if let id = obj["session_id"] as? String {
                sessionID = id
            }
            sessionStarted = true
            consecutiveSilentOutputChunks = 0
            resolveConnectIfPending()
            startSilenceHeartbeat()
            telemetry?.logWSEvent(direction: "recv", eventType: "ws.connect", fields: ["detail": "GPT Live"])
            emit(.connected(backend: "GPT Live"))

        case "session.input_audio.speech_started":
            consecutiveSilentOutputChunks = 0
            let queue = transportQueue
            Task { await queue.dropPendingRadar(reason: .interrupted) }
            emit(.speechStarted)

        case "session.input_audio.speech_stopped":
            emit(.speechStopped)

        case "session.input_transcript.delta":
            if let delta = (obj["delta"] as? String) ?? (obj["text"] as? String), !delta.isEmpty {
                emit(.userTranscript(delta, isFinal: false))
            }

        case "session.input_transcript.done", "session.input_transcript.completed":
            let transcript = ((obj["transcript"] as? String) ?? (obj["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !transcript.isEmpty {
                emit(.userTranscript(transcript, isFinal: true))
            }

        case "session.output_audio.delta":
            guard config.outputAudioEnabled else { return }
            let b64 = (obj["delta"] as? String) ?? (obj["audio"] as? String) ?? ""
            handleOutputAudioBase64(b64)

        case "session.output_transcript.delta":
            if let delta = (obj["delta"] as? String) ?? (obj["text"] as? String), !delta.isEmpty {
                emit(.assistantTextDelta(delta))
            }

        case "session.output_transcript.done", "session.output_transcript.completed":
            let transcript = (obj["transcript"] as? String) ?? (obj["text"] as? String) ?? ""
            emit(.assistantTextDone(transcript))

        case "response.event":
            if let nested = obj["event"] as? [String: Any] {
                handleNestedResponseEvent(nested)
            }

        case "error":
            let msg = extractErrorMessage(from: obj)
            if !sessionStarted {
                failConnectIfPending(GptLiveError.serverError(msg))
            }
            emit(.error(msg))

        case "session.closed":
            let reason = (obj["reason"] as? String)
                ?? (obj["message"] as? String)
                ?? "GPT Live 会话已关闭"
            isOpen = false
            heartbeatTask?.cancel()
            heartbeatTask = nil
            let queue = transportQueue
            Task { await queue.setSessionBusy(responseInFlight: false) }
            if !sessionStarted {
                failConnectIfPending(GptLiveError.closedBeforeStart(reason))
            }
            emit(.disconnected(reason: reason))

        default:
            break
        }
    }

    private func handleNestedResponseEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }

        switch type {
        case "response.created":
            consecutiveSilentOutputChunks = 0
            let queue = transportQueue
            Task { await queue.setSessionBusy(responseInFlight: true) }
            emit(.responseCreated)

        case "response.output_text.delta",
             "response.text.delta",
             "response.output_audio_transcript.delta",
             "response.audio_transcript.delta":
            if let delta = event["delta"] as? String, !delta.isEmpty {
                emit(.assistantTextDelta(delta))
            }

        case "response.output_text.done",
             "response.text.done",
             "response.output_audio_transcript.done",
             "response.audio_transcript.done":
            let text = (event["text"] as? String) ?? (event["transcript"] as? String) ?? ""
            emit(.assistantTextDone(text))

        case "response.output_audio.delta", "response.audio.delta":
            guard config.outputAudioEnabled else { return }
            let b64 = (event["delta"] as? String) ?? (event["audio"] as? String) ?? ""
            handleOutputAudioBase64(b64)

        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any],
                  (item["type"] as? String) == "function_call",
                  let name = item["name"] as? String else {
                return
            }
            let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
            let argsJSON: String
            if let rawStr = item["arguments"] as? String {
                argsJSON = rawStr
            } else if let rawObj = item["arguments"],
                      JSONSerialization.isValidJSONObject(rawObj),
                      let encoded = try? JSONSerialization.data(withJSONObject: rawObj),
                      let encodedStr = String(data: encoded, encoding: .utf8) {
                argsJSON = encodedStr
            } else {
                argsJSON = "{}"
            }
            emit(.functionCall(callID: callID, name: name, argumentsJSON: argsJSON))

        case "response.done", "response.completed", "response.incomplete", "response.cancelled":
            if let response = event["response"] as? [String: Any],
               (response["status"] as? String) == "failed" {
                let errMsg = extractErrorMessage(from: response)
                emit(.error(errMsg))
            }
            let queue = transportQueue
            Task { await queue.setSessionBusy(responseInFlight: false) }
            emit(.responseDone)

        case "response.failed":
            let errMsg = extractErrorMessage(from: event)
            emit(.error(errMsg))
            let queue = transportQueue
            Task { await queue.setSessionBusy(responseInFlight: false) }
            emit(.responseDone)

        default:
            break
        }
    }

    private func handleOutputAudioBase64(_ base64: String) {
        guard !base64.isEmpty, let pcm = Data(base64Encoded: base64), !pcm.isEmpty else { return }
        if trailingSilenceThreshold > 0 && PCMPlaybackQueue.isSilencePCM16(pcm, amplitudeThreshold: 0) {
            consecutiveSilentOutputChunks += 1
            if consecutiveSilentOutputChunks > trailingSilenceThreshold {
                return
            }
        } else {
            consecutiveSilentOutputChunks = 0
        }
        emit(.assistantAudioDelta(pcm))
    }

    private func extractErrorMessage(from obj: [String: Any]) -> String {
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let response = obj["response"] as? [String: Any] {
            if let details = response["status_details"] as? [String: Any],
               let err = details["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty {
                return msg
            }
            if let err = response["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
                return msg
            }
        }
        if let details = obj["status_details"] as? [String: Any],
           let err = details["error"] as? [String: Any],
           let msg = err["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let msg = obj["message"] as? String, !msg.isEmpty {
            return msg
        }
        return "未知 GPT Live 错误"
    }

    // MARK: - Outbound JSON Helper

    private func nextEventID() -> String {
        eventSeq += 1
        return "evt_gptlive_\(eventSeq)"
    }

    private func emit(_ event: RealtimeEvent) {
        onEvent?(event)
    }

    private func sendJSON(_ payload: [String: Any], lane: OutboundLane = .controlAndSniper) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let text = String(data: data, encoding: .utf8) else { return }

        let sender: @Sendable (String) async throws -> Void
        if let override = outboundSenderOverride {
            sender = override
        } else if let ws, isOpen {
            let socket = ws
            sender = { msg in
                try await socket.send(.string(msg))
            }
        } else {
            throw NSError(domain: "CopilotSkydive.GptLive", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "GPT Live WebSocket 未连接"
            ])
        }

        // Extract Sendable telemetry metadata before crossing actor boundaries.
        let wsType = (payload["type"] as? String) ?? ""
        let eventID = payload["event_id"] as? String
        var itemType: String?
        var callID: String?
        var hasImage: Bool?
        var imageDetail: String?
        if let item = payload["item"] as? [String: Any] {
            itemType = item["type"] as? String
            callID = item["call_id"] as? String
            let parts = (item["content"] as? [[String: Any]]) ?? (item["output"] as? [[String: Any]])
            if let parts {
                if let img = parts.first(where: { ($0["type"] as? String) == "input_image" }) {
                    hasImage = true
                    imageDetail = img["detail"] as? String
                } else {
                    hasImage = false
                }
            }
        }

        let capturedItemType = itemType
        let capturedCallID = callID
        let capturedHasImage = hasImage
        let capturedImageDetail = imageDetail
        let logger = telemetry
        let logSend: @Sendable () -> Void = {
            guard let logger, !wsType.isEmpty, wsType != "session.input_audio.append" else { return }
            var meta: [String: Any] = [:]
            if let eventID { meta["event_id"] = eventID }
            if let capturedItemType { meta["item_type"] = capturedItemType }
            if let capturedCallID { meta["call_id"] = capturedCallID }
            if let capturedHasImage { meta["has_image"] = capturedHasImage }
            if let capturedImageDetail { meta["detail"] = capturedImageDetail }
            logger.logWSEvent(direction: "send", eventType: wsType, fields: meta)
        }

        switch lane {
        case .audioPCM(let byteCount):
            await transportQueue.enqueueAudioPCMAndWait(byteCount: byteCount) {
                try? await sender(text)
            }
        case .controlAndSniper:
            try await transportQueue.enqueueControlAndSniper(label: wsType) {
                logSend()
                try await sender(text)
            }
        case .lowRadar:
            _ = await transportQueue.enqueueLowRadarAndWait(label: wsType) {
                logSend()
                try? await sender(text)
            }
        }
    }
}
