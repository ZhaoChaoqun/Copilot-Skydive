import Foundation

public enum RealtimeEvent: Sendable {
    case connected(backend: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped
    case userTranscript(String, isFinal: Bool)
    case responseCreated
    case assistantTextDelta(String)
    case assistantTextDone(String)
    case assistantAudioDelta(Data)
    case functionCall(callID: String, name: String, argumentsJSON: String)
    case responseDone
    case error(String)
}

/// Abstract Realtime WebSocket transport implemented by `RealtimeClient` (and mockable in unit tests).
public protocol RealtimeTransport: Sendable {
    /// Indicates whether the server protocol supports `conversation.item.delete` for sliding-window
    /// screenshot pruning (`true` for Voice Live / OpenAI Realtime; `false` for native `gpt-live`,
    /// which governs vision budget via idle session compaction instead).
    var supportsItemDelete: Bool { get }
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async
    func connect() async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    /// Sends a lightweight, non-triggering L1 text context hint (zero image bytes).
    func sendContextHint(_ text: String) async throws
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws
    /// Sends a screenshot attachment with explicit `input_image.detail` (`"low"` | `"high"` | `"auto"`).
    func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws
    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws
    func createResponse() async throws
    func cancelResponse() async
}

/// Default no-op / forwarding implementations so existing transport mocks keep compiling with zero changes.
public extension RealtimeTransport {
    var supportsItemDelete: Bool { true }

    func sendContextHint(_ text: String) async throws {}

    func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {
        try await sendScreenAttachment(jpeg, caption: caption)
    }
}

/// Native `URLSessionWebSocketTask` Realtime client supporting Azure Voice Live,
/// Azure OpenAI Realtime, and OpenAI Realtime APIs with zero external packages.
public actor RealtimeClient: RealtimeTransport {
    public nonisolated var supportsItemDelete: Bool { true }

    private let config: EnvConfig
    private let auth: AuthProvider
    private let telemetry: TelemetryLogger?
    private let outboundSenderOverride: (@Sendable (String) async throws -> Void)?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var isConnected = false
    private var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    private var sentScreenshotItemIDs: [String] = []
    private var sentContextHintItemIDs: [String] = []
    private static let keepContextHints: Int = 2

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        telemetry: TelemetryLogger? = nil,
        outboundSenderOverride: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.telemetry = telemetry
        self.outboundSenderOverride = outboundSenderOverride
    }

    public func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    /// Pure pruning helper: records `newID` and pops oldest excess IDs beyond `keepLimit`.
    public static func itemsToPrune(existingIDs: inout [String], newID: String, keepLimit: Int) -> [String] {
        existingIDs.append(newID)
        let limit = max(1, keepLimit)
        var evicted: [String] = []
        while existingIDs.count > limit {
            evicted.append(existingIDs.removeFirst())
        }
        return evicted
    }

    /// Builds the `session.update` payload (exposed for deterministic unit tests).
    public static func makeSessionUpdatePayload(
        config: EnvConfig,
        isVoiceLive: Bool,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil
    ) -> [String: Any] {
        var turnDetection: [String: Any] = [
            "type": isVoiceLive ? config.vadType : "server_vad",
            "silence_duration_ms": config.vadSilenceMs,
            // Explicitly attach a fresh screenshot on `speech_stopped` before sending `response.create`
            // so voice first turns never answer blind.
            "create_response": false,
            "interrupt_response": true
        ]
        if isVoiceLive && config.vadType == "azure_semantic_vad" {
            turnDetection["remove_filler_words"] = true
        }

        let protocolMode = config.commandProtocol
        var sessionPayload: [String: Any] = [
            "modalities": ["text"],
            "instructions": ToolSchemas.systemPrompt(
                frontmostBundleID: frontmostBundleID,
                frontmostAppName: frontmostAppName,
                protocolMode: protocolMode
            ),
            "input_audio_format": "pcm16",
            "turn_detection": turnDetection
        ]
        switch protocolMode {
        case .wire:
            // Zero tool-schema prompt bloat in Skydive-Wire v1 mode; omit `tool_choice`.
            sessionPayload["tools"] = [] as [[String: Any]]
        case .functionCall:
            sessionPayload["tools"] = ToolSchemas.realtimeTools()
            sessionPayload["tool_choice"] = "auto"
        }
        if isVoiceLive {
            sessionPayload["input_audio_transcription"] = [
                "model": "azure-speech",
                "language": config.sttLanguage
            ]
        } else {
            sessionPayload["input_audio_transcription"] = [
                "model": "whisper-1"
            ]
        }

        return [
            "type": "session.update",
            "session": sessionPayload
        ]
    }

    /// Computes total UTF-8 character footprint of `instructions` + serialized `tools` JSON
    /// for A/B prompt-bloat comparison between `function_call` and `wire`.
    public static func schemaAndPromptCharCount(
        config: EnvConfig,
        isVoiceLive: Bool = true,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil
    ) -> Int {
        let payload = makeSessionUpdatePayload(
            config: config,
            isVoiceLive: isVoiceLive,
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: frontmostAppName
        )
        guard let session = payload["session"] as? [String: Any] else { return 0 }
        let instructionsChars = (session["instructions"] as? String)?.count ?? 0
        let toolsChars: Int
        if let tools = session["tools"],
           JSONSerialization.isValidJSONObject(tools),
           let data = try? JSONSerialization.data(withJSONObject: tools),
           let str = String(data: data, encoding: .utf8) {
            toolsChars = str.count
        } else {
            toolsChars = 0
        }
        return instructionsChars + toolsChars
    }

    public func connect() async throws {
        disconnect()
        let target = try await auth.realtimeTarget()
        var req = URLRequest(url: target.url)
        req.timeoutInterval = 30
        for (k, v) in target.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let urlSession = URLSession(configuration: .default)
        let ws = urlSession.webSocketTask(with: req)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        self.session = urlSession
        self.task = ws
        self.isConnected = true
        self.sentScreenshotItemIDs.removeAll()
        self.sentContextHintItemIDs.removeAll()

        try await sendSessionUpdate(isVoiceLive: target.isVoiceLive)
        let backendLabel = target.isVoiceLive ? "Voice Live" : "Realtime"
        telemetry?.logWSEvent(direction: "recv", eventType: "ws.connect", fields: ["detail": backendLabel])
        eventHandler?(.connected(backend: backendLabel))

        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(ws)
        }
    }

    public func disconnect() {
        let wasConnected = isConnected
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isConnected = false
        sentScreenshotItemIDs.removeAll()
        sentContextHintItemIDs.removeAll()
        if wasConnected {
            telemetry?.logWSEvent(direction: "send", eventType: "ws.disconnect")
        }
    }

    public func connected() -> Bool {
        isConnected
    }

    // MARK: - Outbound protocol commands

    private func sendSessionUpdate(isVoiceLive: Bool) async throws {
        let front = AXInspector.shared.frontmostApp()
        try await sendJSON(
            Self.makeSessionUpdatePayload(
                config: config,
                isVoiceLive: isVoiceLive,
                frontmostBundleID: front.bundleID,
                frontmostAppName: front.name
            )
        )
    }

    public func appendAudioPCM16(_ pcmData: Data) async {
        guard isConnected, !pcmData.isEmpty else { return }
        let b64 = pcmData.base64EncodedString()
        try? await sendJSON([
            "type": "input_audio_buffer.append",
            "audio": b64
        ])
    }

    /// Sends a tiny, non-triggering L1 foreground UI context hint (`ctx_*` item) with zero image bytes,
    /// keeping a sliding pruning cap of the latest 2 hints so context notes never accumulate unboundedly.
    ///
    /// Integration note for `GptLiveClient` (sibling HardwareAEC/gpt-live branch):
    /// Native `gpt-live-1.1` has no `conversation.item.delete` in `GptLiveProtocol.ClientEvents` and
    /// supports out-of-band context injection directly. `GptLiveClient` should override:
    /// - `public nonisolated var supportsItemDelete: Bool { false }` (activates L3 idle session compaction)
    /// - `public func sendContextHint(_ text: String) async throws` to emit `session.commentary.append`
    ///   (or `session.instructions.append` for persistent context) directly to `gpt-live-1.1` instead of
    ///   creating a `conversation.item.create` item.
    public func sendContextHint(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let itemID = makeItemID(prefix: "ctx")
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "id": itemID,
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": trimmed]
                ]
            ]
        ])
        await pruneOldContextHints(afterAdding: itemID)
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        // Send the user's text as its own permanent item (NEVER added to `sentScreenshotItemIDs`)
        // so subsequent screenshot pruning can NEVER delete the user's original prompt.
        let textItemID = makeItemID(prefix: "usr")
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "id": textItemID,
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": text]
                ]
            ]
        ])
        if let jpg = attachedJPEG {
            try await sendScreenAttachment(jpg, caption: "[Current screen attached for user request]", detail: .high)
        }
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        try await sendScreenAttachment(jpeg, caption: caption, detail: .high)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {
        let itemID = makeItemID(prefix: "img")
        let dataURL = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "id": itemID,
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": caption],
                    ["type": "input_image", "image_url": dataURL, "detail": detail.rawValue]
                ]
            ]
        ])
        await pruneOldScreenshots(afterAdding: itemID)
    }

    public func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callID,
                "output": outputJSON
            ]
        ])
        if let jpg = attachedJPEG {
            try await sendScreenAttachment(jpg, caption: "[Fresh screenshot attached after tool execution]", detail: .high)
        }
        if triggerResponse {
            try await createResponse()
        }
    }

    public func createResponse() async throws {
        try await sendJSON([
            "type": "response.create",
            "response": [
                "modalities": ["text"]
            ]
        ])
    }

    public func cancelResponse() async {
        guard isConnected else { return }
        try? await sendJSON(["type": "response.cancel"])
    }

    private func makeItemID(prefix: String) -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(prefix)_\(hex.prefix(16))"
    }

    private func pruneOldScreenshots(afterAdding newID: String) async {
        let evicted = Self.itemsToPrune(
            existingIDs: &sentScreenshotItemIDs,
            newID: newID,
            keepLimit: config.visionKeepScreenshots
        )
        for oldID in evicted {
            try? await sendJSON([
                "type": "conversation.item.delete",
                "item_id": oldID
            ])
        }
    }

    private func pruneOldContextHints(afterAdding newID: String) async {
        let evicted = Self.itemsToPrune(
            existingIDs: &sentContextHintItemIDs,
            newID: newID,
            keepLimit: Self.keepContextHints
        )
        for oldID in evicted {
            try? await sendJSON([
                "type": "conversation.item.delete",
                "item_id": oldID
            ])
        }
    }

    // MARK: - Low-level WebSocket IO

    private func sendJSON(_ obj: [String: Any]) async throws {
        if let telemetry, let wsType = obj["type"] as? String, wsType != "input_audio_buffer.append" {
            var meta: [String: Any] = [:]
            if let item = obj["item"] as? [String: Any] {
                if let itemType = item["type"] as? String { meta["item_type"] = itemType }
                if let itemID = item["id"] as? String { meta["item_id"] = itemID }
                if let callID = item["call_id"] as? String { meta["call_id"] = callID }
                if let content = item["content"] as? [[String: Any]] {
                    meta["has_image"] = content.contains { ($0["type"] as? String) == "input_image" }
                }
            }
            if let delID = obj["item_id"] as? String { meta["item_id"] = delID }
            telemetry.logWSEvent(direction: "send", eventType: wsType, fields: meta)
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [])
        guard let text = String(data: data, encoding: .utf8) else { return }
        if let override = outboundSenderOverride {
            try await override(text)
            return
        }
        guard let ws = task, isConnected else {
            throw NSError(domain: "CopilotSkydive.Realtime", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebSocket 未连接"])
        }
        try await ws.send(.string(text))
    }

    private func runReceiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let msg = try await ws.receive()
                switch msg {
                case .string(let text):
                    handleServerMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleServerMessage(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    isConnected = false
                    eventHandler?(.disconnected(reason: error.localizedDescription))
                }
                break
            }
        }
    }

    private func handleServerMessage(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "input_audio_buffer.speech_started":
            eventHandler?(.speechStarted)

        case "input_audio_buffer.speech_stopped":
            eventHandler?(.speechStopped)

        case "conversation.item.input_audio_transcription.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                eventHandler?(.userTranscript(delta, isFinal: false))
            }

        case "conversation.item.input_audio_transcription.completed":
            if let t = json["transcript"] as? String, !t.isEmpty {
                eventHandler?(.userTranscript(t.trimmingCharacters(in: .whitespacesAndNewlines), isFinal: true))
            }

        case "response.created":
            eventHandler?(.responseCreated)

        case "response.text.delta", "response.audio_transcript.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                eventHandler?(.assistantTextDelta(delta))
            }

        case "response.text.done", "response.audio_transcript.done":
            if let text = (json["text"] as? String) ?? (json["transcript"] as? String) {
                eventHandler?(.assistantTextDone(text))
            }

        case "response.function_call_arguments.done":
            let callID = (json["call_id"] as? String) ?? UUID().uuidString
            let name = (json["name"] as? String) ?? ""
            let args = (json["arguments"] as? String) ?? "{}"
            if !name.isEmpty {
                eventHandler?(.functionCall(callID: callID, name: name, argumentsJSON: args))
            }

        case "response.done":
            eventHandler?(.responseDone)

        case "error":
            let errObj = json["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? "Realtime API error"
            eventHandler?(.error(msg))

        default:
            break
        }
    }
}
