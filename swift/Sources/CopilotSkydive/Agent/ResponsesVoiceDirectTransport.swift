import Foundation

/// Composite `RealtimeTransport` implementing `SKYDIVE_BACKEND=responses-direct` ("Option 2"):
/// - Voice capture -> `AzureTranscriptionClient` (`azure-streaming-asr` over Voice Live v1)
/// - Vision + reasoning -> `ResponsesClient` (`gpt-4.1` over Azure `/openai/v1/responses` SSE)
/// - Streaming line DSL (`Skydive-Wire v1`) by default when `SKYDIVE_COMMAND_PROTOCOL` is unset,
///   or full function-calling tools when `SKYDIVE_COMMAND_PROTOCOL=function_call`
/// - Dynamic dual-speed reasoning: defaults to `.none` (0 reasoning tokens) for fast steps,
///   escalates to `.low` on retry / error recovery / multi-step planning via
///   `ResponsesClient.recommendedEffort(...)`, and drops back to base effort on subsequent
///   straightforward steps.
public actor ResponsesVoiceDirectTransport: RealtimeTransport {
    private enum ChildEvent: Sendable {
        case transcription(AzureTranscriptionEvent)
        case responses(RealtimeEvent)
    }

    public nonisolated var supportsItemDelete: Bool { false }

    public let transcriptionClient: any AzureTranscriptionTransport
    public let responsesClient: ResponsesClient

    private let config: EnvConfig
    private let telemetry: TelemetryLogger
    private let baseReasoningEffort: ResponsesReasoningEffort

    private var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    private var childHandlersWired = false
    private var childEventContinuation: AsyncStream<ChildEvent>.Continuation?
    private var childEventPumpTask: Task<Void, Never>?
    private var isConnected = false
    private var partialTranscriptBuffer = ""
    private var lastTurnFailed = false
    private var pendingToolRetryEscalation = false
    private var lastAppliedEffort: ResponsesReasoningEffort

    deinit {
        childEventContinuation?.finish()
        childEventPumpTask?.cancel()
    }

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        telemetry: TelemetryLogger = .shared,
        transcriptionClient: (any AzureTranscriptionTransport)? = nil,
        responsesClient: ResponsesClient? = nil
    ) {
        let resolvedAuth = auth ?? AuthProvider(config: config)
        self.config = config
        self.telemetry = telemetry
        self.baseReasoningEffort = config.responsesReasoningEffort
        self.lastAppliedEffort = config.responsesReasoningEffort

        if let transcriptionClient {
            self.transcriptionClient = transcriptionClient
        } else {
            self.transcriptionClient = AzureTranscriptionClient(
                config: config,
                configuration: Self.makeTranscriptionConfiguration(config: config),
                auth: resolvedAuth
            )
        }

        if let responsesClient {
            self.responsesClient = responsesClient
        } else {
            self.responsesClient = ResponsesClient(
                config: config,
                auth: resolvedAuth,
                model: config.responsesModel,
                instructions: Self.makeSystemInstructions(config: config),
                reasoningEffort: config.responsesReasoningEffort,
                maxRetainedScreenshots: config.responsesMaxRetainedScreenshots,
                tools: Self.makeToolDefinitions(config: config),
                telemetry: telemetry
            )
        }
    }

    // MARK: - Pure Configuration & Reasoning Builders

    /// Builds system instructions for `ResponsesClient`:
    /// - `.wire` mode: concise `ToolSchemas.systemPrompt(..., protocolMode: .wire)` containing `SkydiveWire.wireSystemPromptSection()`
    /// - `.functionCall` mode: full function-calling prompt (`ToolSchemas.systemPrompt(..., protocolMode: .functionCall)`)
    public static func makeSystemInstructions(
        config: EnvConfig,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil
    ) -> String {
        ToolSchemas.systemPrompt(
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: frontmostAppName,
            protocolMode: config.commandProtocol
        )
    }

    /// Returns empty tools in `.wire` mode (line-streaming DSL) or all Responses API tool definitions in `.functionCall` mode.
    public static func makeToolDefinitions(config: EnvConfig) -> [ResponsesToolDefinition] {
        config.commandProtocol == .wire ? [] : ResponsesToolDefinition.fromRealtimeTools()
    }

    /// Constructs `AzureTranscriptionConfiguration` from `EnvConfig`.
    public static func makeTranscriptionConfiguration(config: EnvConfig) -> AzureTranscriptionConfiguration {
        AzureTranscriptionConfiguration(
            rawModel: config.transcriptionModel,
            language: config.transcriptionLanguage,
            sampleRate: 24_000,
            turnDetectionMode: config.transcriptionTurnDetectionMode,
            vadConfiguration: .default
        )
    }

    /// Resolves dynamic dual-speed reasoning effort via `ResponsesClient.recommendedEffort(...)`.
    /// Escalates to at least `.low` when retrying / recovering from an error or handling multi-step planning,
    /// and returns to `base` (default `.none`) for straightforward steps.
    public static func evaluateEffort(
        base: ResponsesReasoningEffort,
        isRetry: Bool,
        multiStepHint: Bool
    ) -> ResponsesReasoningEffort {
        let recommended = ResponsesClient.recommendedEffort(
            isRetry: isRetry,
            multiStepHint: multiStepHint
        )
        if isRetry || multiStepHint {
            return effortRank(recommended) > effortRank(base) ? recommended : base
        }
        return base
    }

    private static func effortRank(_ effort: ResponsesReasoningEffort) -> Int {
        switch effort {
        case .none: return 0
        case .low: return 1
        case .medium: return 2
        case .high: return 3
        }
    }

    /// Detects error / no-effect / blocked signals in `[WIRE_RESULTS]` or tool output JSON that warrant retry escalation.
    public static func containsFailureOrRetrySignal(_ text: String) -> Bool {
        if text.contains("[ERR]") {
            return true
        }
        let compact = text.lowercased().replacingOccurrences(of: " ", with: "")
        let markers = [
            "\"ok\":false",
            "\"blocked\":true",
            "\"blocked_dock_click\":true",
            "\"no_effect\":true",
            "\"app_switched_unexpectedly\":true",
            "\"interrupted\":true"
        ]
        if markers.contains(where: { compact.contains($0) }) {
            return true
        }
        if compact.contains("\"error\":\""), !compact.contains("\"error\":\"\"") {
            return true
        }
        return false
    }

    /// Detects explicit multi-step planning cues in the raw user request portion (ignoring `[Frontmost app: ...]` scaffolding).
    public static func containsMultiStepPlanningHint(_ enrichedOrRawText: String) -> Bool {
        let userPortion = extractUserRequestPortion(from: enrichedOrRawText).lowercased()
        guard !userPortion.isEmpty else { return false }

        let cnCues = [
            "然后", "接着", "再帮我", "第一步", "第二步", "分步骤",
            "规划", "计划", "对比", "总结所有", "批量", "并发送", "并保存"
        ]
        if cnCues.contains(where: { userPortion.contains($0) }) {
            return true
        }
        if userPortion.contains("先") && userPortion.contains("再") {
            return true
        }

        let enCues = [
            "and then", "step by step", "after that", "multi-step"
        ]
        if enCues.contains(where: { userPortion.contains($0) }) {
            return true
        }
        if userPortion.contains("first ") && userPortion.contains("then ") {
            return true
        }
        if userPortion.contains("compare ") && userPortion.contains("and ") {
            return true
        }
        return false
    }

    private static func extractUserRequestPortion(from text: String) -> String {
        if let range = text.range(of: "User request:", options: .backwards) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip leading `[Frontmost app: ...]` tag when present on a single-line prompt.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[Frontmost app:"), let closeBracket = trimmed.firstIndex(of: "]") {
            let after = trimmed.index(after: closeBracket)
            let remainder = String(trimmed[after...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let lastLine = remainder.components(separatedBy: .newlines).last,
               !lastLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return remainder
        }
        return trimmed
    }

    // MARK: - RealtimeTransport Conformance

    public func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.eventHandler = handler
        await ensureChildHandlersWired()
    }

    public func connect() async throws {
        await ensureChildHandlersWired()
        try await responsesClient.connect()
        // Non-blocking cold-start prewarm: warm TLS 1.3 + HTTP/2 + Auth before Turn 1
        // in parallel with the transcription WebSocket handshake.
        let client = responsesClient
        Task {
            await client.prewarmConnection()
        }
        try await transcriptionClient.connect()
        isConnected = true
        eventHandler?(.connected(backend: "Responses Direct (\(config.responsesModel))"))
    }

    public func disconnect() async {
        isConnected = false
        partialTranscriptBuffer = ""
        await transcriptionClient.disconnect()
        await responsesClient.disconnect()
    }

    public func connected() async -> Bool {
        isConnected
    }

    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty else { return }
        await transcriptionClient.appendAudioPCM16(pcmData)
    }

    public func commitAudioBuffer() async throws {
        try await transcriptionClient.commitAudioBuffer()
    }

    public func clearAudioBuffer() async throws {
        try await transcriptionClient.clearAudioBuffer()
    }

    public func sendContextHint(_ text: String) async throws {
        try await responsesClient.sendContextHint(text)
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        if text.hasPrefix("[WIRE_RESULTS]") {
            let isRetry = Self.containsFailureOrRetrySignal(text) || lastTurnFailed
            let effort = Self.evaluateEffort(base: baseReasoningEffort, isRetry: isRetry, multiStepHint: false)
            await applyEffort(effort)
        } else {
            let isRetry = lastTurnFailed
            let multiStep = Self.containsMultiStepPlanningHint(text)
            let effort = Self.evaluateEffort(base: baseReasoningEffort, isRetry: isRetry, multiStepHint: multiStep)
            await applyEffort(effort)
        }
        try await responsesClient.sendUserText(text, attachedJPEG: attachedJPEG, triggerResponse: triggerResponse)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        try await responsesClient.sendScreenAttachment(jpeg, caption: caption)
    }

    public func sendToolOutput(
        callID: String,
        outputJSON: String,
        attachedJPEG: Data? = nil,
        triggerResponse: Bool = true
    ) async throws {
        if Self.containsFailureOrRetrySignal(outputJSON) {
            pendingToolRetryEscalation = true
        }
        if triggerResponse {
            let isRetry = pendingToolRetryEscalation || lastTurnFailed
            pendingToolRetryEscalation = false
            let effort = Self.evaluateEffort(base: baseReasoningEffort, isRetry: isRetry, multiStepHint: false)
            await applyEffort(effort)
        }
        try await responsesClient.sendToolOutput(
            callID: callID,
            outputJSON: outputJSON,
            attachedJPEG: attachedJPEG,
            triggerResponse: triggerResponse
        )
    }

    public func cancelResponse() async {
        await responsesClient.cancelResponse()
    }

    public func createResponse() async throws {
        let isRetry = pendingToolRetryEscalation || lastTurnFailed
        pendingToolRetryEscalation = false
        let effort = Self.evaluateEffort(base: baseReasoningEffort, isRetry: isRetry, multiStepHint: false)
        await applyEffort(effort)
        try await responsesClient.createResponse()
    }

    // MARK: - Introspection & Dynamic Control

    @discardableResult
    public func applyDynamicReasoningEffort(
        isRetry: Bool = false,
        multiStepHint: Bool = false
    ) async -> ResponsesReasoningEffort {
        let effort = Self.evaluateEffort(base: baseReasoningEffort, isRetry: isRetry, multiStepHint: multiStepHint)
        await applyEffort(effort)
        return effort
    }

    public func currentReasoningEffort() async -> ResponsesReasoningEffort {
        await responsesClient.currentReasoningEffort()
    }

    public func currentUsageSummary() async -> ResponsesUsageTotals {
        await responsesClient.currentUsageSummary()
    }

    public nonisolated func consumeLastEndpointLatencyMs() -> Double? {
        transcriptionClient.consumeLastEndpointLatencyMs()
    }

    public func updateInstructions(frontmostBundleID: String? = nil, frontmostAppName: String? = nil) async {
        let updated = Self.makeSystemInstructions(
            config: config,
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: frontmostAppName
        )
        await responsesClient.setInstructions(updated)
    }

    public func resetConversation(rotateCacheKey: Bool = false) async {
        lastTurnFailed = false
        pendingToolRetryEscalation = false
        partialTranscriptBuffer = ""
        await applyEffort(baseReasoningEffort)
        await responsesClient.resetConversation(rotateCacheKey: rotateCacheKey)
    }

    // MARK: - Event Bridging

    private func ensureChildHandlersWired() async {
        guard !childHandlersWired else { return }
        childHandlersWired = true

        var capturedContinuation: AsyncStream<ChildEvent>.Continuation?
        let stream = AsyncStream<ChildEvent> { continuation in
            capturedContinuation = continuation
        }
        guard let continuation = capturedContinuation else { return }
        self.childEventContinuation = continuation

        self.childEventPumpTask = Task { [weak self] in
            for await childEvent in stream {
                guard let self else { break }
                switch childEvent {
                case .transcription(let event):
                    await self.handleTranscriptionEvent(event)
                case .responses(let event):
                    await self.handleResponsesEvent(event)
                }
            }
        }

        await transcriptionClient.setEventHandler { event in
            continuation.yield(.transcription(event))
        }
        await responsesClient.setEventHandler { event in
            continuation.yield(.responses(event))
        }
    }

    private func applyEffort(_ effort: ResponsesReasoningEffort) async {
        lastAppliedEffort = effort
        await responsesClient.setReasoningEffort(effort)
    }

    private func handleTranscriptionEvent(_ event: AzureTranscriptionEvent) {
        switch event {
        case .connected(let model):
            telemetry.logEvent("transcription.connected", fields: [
                "model": model,
                "vad": config.transcriptionVAD
            ])

        case .disconnected(let reason):
            if isConnected {
                isConnected = false
                eventHandler?(.disconnected(reason: "transcription: \(reason)"))
            }

        case .speechStarted:
            partialTranscriptBuffer = ""
            // Re-warm pooled HTTP/2 socket silently while the user speaks if idle > 45s.
            let client = responsesClient
            Task {
                await client.prewarmConnection(maxIdleSeconds: 45)
            }
            eventHandler?(.speechStarted)

        case .speechStopped:
            eventHandler?(.speechStopped)

        case .intermediateHypothesis(let text):
            partialTranscriptBuffer = text
            eventHandler?(.userTranscript(text, isFinal: false))

        case .delta(let text):
            partialTranscriptBuffer += text
            eventHandler?(.userTranscript(partialTranscriptBuffer, isFinal: false))

        case .completed(_, let transcript):
            partialTranscriptBuffer = ""
            eventHandler?(.userTranscript(transcript, isFinal: true))

        case .error(let code, let message):
            let detail: String
            if let code, !code.isEmpty {
                detail = "[\(code)] \(message)"
            } else {
                detail = message
            }
            telemetry.logError(detail, context: "AzureTranscriptionClient")
            eventHandler?(.error("Transcription error: \(detail)"))
        }
    }

    private func handleResponsesEvent(_ event: RealtimeEvent) {
        switch event {
        case .connected:
            // Composite `connect()` emits the single unified `.connected` event once both clients are ready.
            break

        case .disconnected(let reason):
            if isConnected {
                isConnected = false
                eventHandler?(.disconnected(reason: reason))
            }

        case .error(let message):
            lastTurnFailed = true
            eventHandler?(.error(message))

        case .responseDone:
            lastTurnFailed = false
            eventHandler?(.responseDone)

        case .speechStarted,
             .speechStopped,
             .userTranscript,
             .responseCreated,
             .assistantTextDelta,
             .assistantTextDone,
             .functionCall:
            eventHandler?(event)
        }
    }
}
