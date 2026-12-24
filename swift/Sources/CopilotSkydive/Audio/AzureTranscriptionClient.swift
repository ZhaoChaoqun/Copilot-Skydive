import Foundation

// MARK: - Models

/// Standalone Azure Voice Live v1 Realtime transcription models (`intent=transcription`).
/// Model selection is always sent inside `session.update`, never in the WebSocket URL query string.
public enum AzureTranscriptionModel: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case maiTranscribe2Streaming = "mai-transcribe-2-streaming"
    case maiTranscribe25Streaming = "mai-transcribe-2.5-streaming"
    case maiTranscribe2 = "mai-transcribe-2"
    case azureSpeech = "azure-speech"
    case azureSpeechStreaming = "azure-speech-streaming"
    case gpt4oTranscribe = "gpt-4o-transcribe"

    public static let `default`: AzureTranscriptionModel = .maiTranscribe2Streaming

    /// Whether this model emits streaming replaceable `intermediate` / `delta` hypotheses.
    public var supportsStreamingPartials: Bool {
        switch self {
        case .maiTranscribe2Streaming, .maiTranscribe25Streaming, .azureSpeechStreaming:
            return true
        case .maiTranscribe2, .azureSpeech, .gpt4oTranscribe:
            return false
        }
    }

    /// Whether this model uses client-committed turns (`turn_detection: null`) by default in GA v1.
    public var prefersClientCommit: Bool {
        switch self {
        case .maiTranscribe2Streaming, .maiTranscribe25Streaming, .maiTranscribe2:
            return true
        case .azureSpeech, .azureSpeechStreaming, .gpt4oTranscribe:
            return false
        }
    }
}

// MARK: - Configuration, Events & Errors

/// Runtime configuration for `AzureTranscriptionClient`.
public struct AzureTranscriptionConfiguration: Sendable, Equatable {
    public var model: String
    public var language: String?
    public var sampleRate: Int
    public var turnDetectionMode: AzureTurnDetectionMode
    public var vadConfiguration: HybridVoiceActivityDetector.Configuration
    public var endpoint: String?
    public var customURL: String?
    public var apiVersion: String
    public var maxBufferedChunks: Int
    /// Local idle silence timeout (seconds) before proactively closing an idle WebSocket into `.dormant`
    /// while keeping local Silero VAD + `preRollBuffer` active (`<= 0` disables local auto-dormancy).
    public var idleDormancySeconds: Double

    public var serverVADEnabled: Bool {
        turnDetectionMode.serverVADEnabled
    }

    public init(
        model: AzureTranscriptionModel = .default,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD,
        vadConfiguration: HybridVoiceActivityDetector.Configuration = .default,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1",
        maxBufferedChunks: Int = 120,
        idleDormancySeconds: Double = 60.0
    ) {
        self.init(
            rawModel: model.rawValue,
            language: language,
            sampleRate: sampleRate,
            turnDetectionMode: turnDetectionMode,
            vadConfiguration: vadConfiguration,
            endpoint: endpoint,
            customURL: customURL,
            apiVersion: apiVersion,
            maxBufferedChunks: maxBufferedChunks,
            idleDormancySeconds: idleDormancySeconds
        )
    }

    public init(
        rawModel: String,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD,
        vadConfiguration: HybridVoiceActivityDetector.Configuration = .default,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1",
        maxBufferedChunks: Int = 120,
        idleDormancySeconds: Double = 60.0
    ) {
        self.model = rawModel
        let trimmedLang = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        self.sampleRate = max(1, sampleRate)
        self.turnDetectionMode = turnDetectionMode
        self.vadConfiguration = vadConfiguration
        self.endpoint = endpoint
        self.customURL = customURL
        self.apiVersion = apiVersion
        self.maxBufferedChunks = max(1, maxBufferedChunks)
        self.idleDormancySeconds = (idleDormancySeconds.isFinite && idleDormancySeconds > 0) ? idleDormancySeconds : 0.0
    }
}

/// Public events emitted by `AzureTranscriptionClient`.
public enum AzureTranscriptionEvent: Sendable, Equatable {
    case connected(model: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped(endpointLatencyMs: Double? = nil, metrics: SpeechUtteranceMetrics? = nil)
    case intermediateHypothesis(String)
    case delta(String)
    case completed(itemID: String, transcript: String, metrics: SpeechUtteranceMetrics? = nil)
    case error(code: String?, message: String)
}

/// Errors thrown by `AzureTranscriptionClient`.
public enum AzureTranscriptionError: LocalizedError, Sendable, Equatable {
    case missingEndpoint
    case invalidURL(String)
    case notConnected
    case handshakeTimeout
    case serverError(code: String?, message: String)

    public var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "Missing Azure endpoint (configure AZURE_OPENAI_ENDPOINT or supply endpoint/customURL)"
        case .invalidURL(let raw):
            return "Invalid Azure Voice Live transcription URL: \(raw)"
        case .notConnected:
            return "Azure transcription WebSocket is not connected"
        case .handshakeTimeout:
            return "Timed out waiting for Azure Voice Live session.updated handshake"
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "Azure transcription server error [\(code)]: \(message)"
            }
            return "Azure transcription server error: \(message)"
        }
    }
}

/// Protocol abstraction for standalone transcription clients (allows mocking in session orchestrators).
public protocol AzureTranscriptionTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async
    func connect() async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    func commitAudioBuffer() async throws
    func clearAudioBuffer() async throws
    /// Returns and clears the measured client-side endpointing latency (ms) from the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
    /// Returns the runtime-active VAD telemetry tag (e.g. `"silero_vad"`, `"silero_vad+smart_turn"`,
    /// `"client_energy"`, `"client_energy+smart_turn"`, `"azure_semantic_vad"`, `"server_vad"`, `"manual"`),
    /// or `nil` when the transport does not expose runtime detector state.
    func activeVADMode() async -> String?
    /// Registers an optional lightweight callback fired when the transcription transport transitions
    /// into or out of silent `.dormant` mode without emitting noisy protocol events.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
}

public extension AzureTranscriptionTransport {
    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    func activeVADMode() async -> String? { nil }
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
}

private final class AtomicLastValueBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    func store(_ value: T?) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    func take() -> T? {
        lock.lock()
        let value = stored
        stored = nil
        lock.unlock()
        return value
    }
}

// MARK: - AzureTranscriptionClient

/// Standalone Azure Voice Live v1 Realtime Transcription client (`intent=transcription`)
/// built directly on `URLSessionWebSocketTask` with zero external dependencies.
public actor AzureTranscriptionClient: AzureTranscriptionTransport {
    public enum HandshakeState: String, Sendable, Equatable {
        case idle
        case awaitingSessionCreated
        case awaitingSessionUpdated
        case ready
        case dormant
    }

    private enum PendingAction: Sendable {
        /// Pre-VAD audio buffered during cold-start handshake.
        case audio(Data)
        /// Already-VAD-processed audio (pre-roll + speech frames) queued during dormant wake-up;
        /// flushed directly via `sendAudioAppend` without running `vad.process` a second time.
        case rawAudio(Data)
        case commit(metrics: SpeechUtteranceMetrics?)
        case clear
    }

    private struct PendingCommitEntry: Sendable {
        let token: UUID
        let metrics: SpeechUtteranceMetrics?
    }

    private static let defaultRealtimePath = "/voice-live/realtime"
    private static let maxTrackedCommittedItemIDs = 64
    public static let defaultReconnectBackoffSeconds: [Double] = [0.5, 1.5, 3.0]

    private let config: EnvConfig
    private var configuration: AzureTranscriptionConfiguration
    private let auth: AuthProvider
    private let headersOverride: (@Sendable () async throws -> [String: String])?
    private let outboundSenderOverride: (@Sendable (String) async throws -> Void)?
    private let turnPredictor: (any AcousticTurnPredictor)?
    private let speechDetector: (any SpeechActivityDetector)?
    private let telemetry: TelemetryLogger
    private let reconnectBackoffSeconds: [Double]

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var idleDormancyTask: Task<Void, Never>?

    private var handshakeState: HandshakeState = .idle
    private var explicitlyDisconnected = false
    private var wakingFromDormant = false
    private var isFlushingPending = false
    private var serverVADSpeechActive = false
    private var reconnectCount = 0
    private var pendingActions: [PendingAction] = []
    private var committedItemIDs: [String] = []
    private var pendingCommitMetrics: [PendingCommitEntry] = []
    private var committedItemMetrics: [String: SpeechUtteranceMetrics?] = [:]
    private var lastCommittedItemID: String?
    private var confirmedModel: String
    private var activeSessionID: String?
    private var vad: HybridVoiceActivityDetector
    private let lastEndpointLatencyMs = AtomicLastValueBox<Double>()
    private var eventHandler: (@Sendable (AzureTranscriptionEvent) -> Void)?
    private var dormancyHandler: (@Sendable (Bool) -> Void)?
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    public nonisolated func consumeLastEndpointLatencyMs() -> Double? {
        lastEndpointLatencyMs.take()
    }

    public init(
        config: EnvConfig = .shared,
        configuration: AzureTranscriptionConfiguration = AzureTranscriptionConfiguration(),
        auth: AuthProvider? = nil,
        headersOverride: (@Sendable () async throws -> [String: String])? = nil,
        outboundSenderOverride: (@Sendable (String) async throws -> Void)? = nil,
        turnPredictor: (any AcousticTurnPredictor)? = nil,
        useDefaultTurnPredictor: Bool? = nil,
        speechDetector: (any SpeechActivityDetector)? = nil,
        useDefaultSpeechDetector: Bool? = nil,
        telemetry: TelemetryLogger = .shared,
        reconnectBackoffSeconds: [Double] = AzureTranscriptionClient.defaultReconnectBackoffSeconds
    ) {
        self.config = config
        self.configuration = configuration
        self.auth = auth ?? AuthProvider(config: config)
        self.headersOverride = headersOverride
        self.outboundSenderOverride = outboundSenderOverride
        self.telemetry = telemetry
        self.reconnectBackoffSeconds = reconnectBackoffSeconds
        self.confirmedModel = configuration.model

        let resolvedPredictor: (any AcousticTurnPredictor)?
        if let turnPredictor {
            resolvedPredictor = turnPredictor
        } else if configuration.turnDetectionMode.serverVADEnabled {
            // Route B (`azure_semantic_vad` / `server_vad`) delegates EOU to Azure — skip loading local Smart-Turn.
            resolvedPredictor = nil
        } else {
            let shouldUseDefault = useDefaultTurnPredictor
                ?? (outboundSenderOverride == nil || config.bool("SKYDIVE_SMART_TURN", default: false))
            resolvedPredictor = shouldUseDefault
                ? SmartTurnCoreMLPredictor.loadDefaultIfAvailable(config: config)
                : nil
        }
        self.turnPredictor = resolvedPredictor

        let resolvedSpeechDetector: (any SpeechActivityDetector)?
        if let speechDetector {
            resolvedSpeechDetector = speechDetector
        } else {
            let shouldUseDefaultSpeech = useDefaultSpeechDetector ?? (outboundSenderOverride == nil)
            resolvedSpeechDetector = shouldUseDefaultSpeech
                ? SileroVADCoreMLDetector.loadDefaultIfAvailable(config: config, telemetry: telemetry)
                : nil
        }
        self.speechDetector = resolvedSpeechDetector

        self.vad = HybridVoiceActivityDetector(
            configuration: configuration.vadConfiguration,
            predictor: resolvedPredictor,
            speechDetector: resolvedSpeechDetector
        )
    }

    // MARK: - Pure Static Builders

    /// Builds the standalone Azure Voice Live v1 transcription WebSocket URL:
    /// `wss://<prefix>.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription`
    ///
    /// Precedence: `customURL` > `endpoint` > `config["SKYDIVE_TRANSCRIPTION_URL"]` > `config.azureEndpoint`.
    /// Normalizes `https://` -> `wss://`, `http://` -> `ws://`, and `.openai.azure.com` / `.services.ai.azure.com`
    /// -> `.cognitiveservices.azure.com`. Always strips any `model` query parameter because model selection
    /// belongs exclusively in `session.update`.
    public static func buildWebSocketURL(
        config: EnvConfig = .shared,
        endpoint: String? = nil,
        customURL: String? = nil,
        apiVersion: String = "v1"
    ) throws -> URL {
        let trimmedCustom = customURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEndpoint = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envCustom = config["SKYDIVE_TRANSCRIPTION_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envEndpoint = config.azureEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawSource: String
        let preserveCustomPath: Bool

        if let c = trimmedCustom, !c.isEmpty {
            rawSource = c
            preserveCustomPath = true
        } else if let e = trimmedEndpoint, !e.isEmpty {
            rawSource = e
            preserveCustomPath = false
        } else if let ec = envCustom, !ec.isEmpty {
            rawSource = ec
            preserveCustomPath = true
        } else if let ee = envEndpoint, !ee.isEmpty {
            // Derive host prefix cleanly from EnvConfig.azureResourceHostPrefix for standard
            // single-label Azure OpenAI / AI endpoints, while preserving custom or localhost URLs.
            if let prefix = config.azureResourceHostPrefix,
               !prefix.isEmpty,
               shouldUseHostPrefixShortcut(ee) {
                rawSource = "wss://\(prefix).cognitiveservices.azure.com\(defaultRealtimePath)"
            } else {
                rawSource = ee
            }
            preserveCustomPath = false
        } else {
            throw AzureTranscriptionError.missingEndpoint
        }

        let normalizedInput = normalizeInputToURLString(rawSource)
        guard var components = URLComponents(string: normalizedInput),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty else {
            throw AzureTranscriptionError.invalidURL(rawSource)
        }

        switch scheme {
        case "https", "wss":
            components.scheme = "wss"
        case "http", "ws":
            components.scheme = "ws"
        default:
            throw AzureTranscriptionError.invalidURL(rawSource)
        }

        components.host = normalizeAzureHost(rawHost)

        if !preserveCustomPath || components.path.isEmpty || components.path == "/" {
            components.path = defaultRealtimePath
        }

        // Enforce api-version & intent=transcription and ALWAYS strip any `model` query parameter
        // (model is selected exclusively in `session.update`).
        var resolvedApiVersion = apiVersion
        var extraItems: [URLQueryItem] = []

        if preserveCustomPath, let existingItems = components.queryItems {
            for item in existingItems {
                let lowerName = item.name.lowercased()
                if lowerName == "model" || lowerName == "intent" {
                    continue
                } else if lowerName == "api-version" {
                    if let val = item.value, !val.isEmpty {
                        resolvedApiVersion = val
                    }
                } else {
                    extraItems.append(item)
                }
            }
        }

        var finalQueryItems = [
            URLQueryItem(name: "api-version", value: resolvedApiVersion),
            URLQueryItem(name: "intent", value: "transcription")
        ]
        finalQueryItems.append(contentsOf: extraItems)
        components.queryItems = finalQueryItems

        guard let url = components.url else {
            throw AzureTranscriptionError.invalidURL(rawSource)
        }
        return url
    }

    /// Builds the GA v1 standalone transcription `session.update` payload.
    /// Emits explicit JSON `null` (`NSNull()`) for `turn_detection` unless `.serverVAD` is configured.
    public static func makeSessionUpdatePayload(
        model: String = AzureTranscriptionModel.default.rawValue,
        language: String? = nil,
        sampleRate: Int = 24_000,
        turnDetectionMode: AzureTurnDetectionMode = .clientEnergyVAD
    ) -> [String: Any] {
        var transcription: [String: Any] = [
            "model": model
        ]
        if let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
            transcription["language"] = lang
        }

        let turnDetectionValue: Any
        switch turnDetectionMode {
        case .clientEnergyVAD, .manualCommit:
            turnDetectionValue = NSNull()
        case .serverVAD(let type, let silenceDurationMs):
            turnDetectionValue = [
                "type": type,
                "silence_duration_ms": silenceDurationMs
            ] as [String: Any]
        }

        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": sampleRate
                        ],
                        "transcription": transcription,
                        "turn_detection": turnDetectionValue
                    ]
                ]
            ]
        ]
    }

    /// Convenience overload reading all parameters from `AzureTranscriptionConfiguration`.
    public static func makeSessionUpdatePayload(
        configuration: AzureTranscriptionConfiguration
    ) -> [String: Any] {
        makeSessionUpdatePayload(
            model: configuration.model,
            language: configuration.language,
            sampleRate: configuration.sampleRate,
            turnDetectionMode: configuration.turnDetectionMode
        )
    }

    // MARK: - Event Handler & Inspection

    public func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) {
        self.eventHandler = handler
    }

    public func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {
        self.dormancyHandler = handler
        handler(handshakeState == .dormant)
    }

    public func connected() -> Bool {
        handshakeState == .ready || handshakeState == .dormant
    }

    public func currentHandshakeState() -> HandshakeState {
        handshakeState
    }

    public func totalReconnectCount() -> Int {
        reconnectCount
    }

    public func bufferedChunkCount() -> Int {
        pendingActions.reduce(0) { count, action in
            switch action {
            case .audio, .rawAudio: return count + 1
            case .commit, .clear: return count
            }
        }
    }

    public func activeModelName() -> String {
        confirmedModel
    }

    public func smartTurnEnabled() -> Bool {
        vad.predictor != nil
    }

    public func sileroVADEnabled() -> Bool {
        vad.speechDetector != nil
    }

    /// Resolves the accurate runtime VAD telemetry tag from the active turn-detection mode and
    /// loaded local CoreML detectors, reserving `"client_energy"` strictly for the energy-only fallback path.
    public static func resolveVADTag(
        turnDetectionMode: AzureTurnDetectionMode,
        hasSpeechDetector: Bool,
        hasTurnPredictor: Bool
    ) -> String {
        switch turnDetectionMode {
        case .serverVAD(let type, _):
            return type
        case .manualCommit:
            return "manual"
        case .clientEnergyVAD:
            switch (hasSpeechDetector, hasTurnPredictor) {
            case (true, true):
                return "silero_vad+smart_turn"
            case (true, false):
                return "silero_vad"
            case (false, true):
                return "client_energy+smart_turn"
            case (false, false):
                return "client_energy"
            }
        }
    }

    public func activeVADMode() async -> String? {
        Self.resolveVADTag(
            turnDetectionMode: configuration.turnDetectionMode,
            hasSpeechDetector: vad.speechDetector != nil,
            hasTurnPredictor: vad.predictor != nil
        )
    }

    // MARK: - Connection Lifecycle

    public func connect() async throws {
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: nil)
        explicitlyDisconnected = false
        confirmedModel = configuration.model
        vad.reset()

        try await openWebSocketConnection()
    }

    private func openWebSocketConnection() async throws {
        let url = try Self.buildWebSocketURL(
            config: config,
            endpoint: configuration.endpoint,
            customURL: configuration.customURL,
            apiVersion: configuration.apiVersion
        )

        if outboundSenderOverride != nil {
            if let headersOverride {
                _ = try await headersOverride()
            }
            guard !explicitlyDisconnected else { return }
            handshakeState = .awaitingSessionCreated
            return
        }

        let headers = try await resolveRequestHeaders()
        guard !explicitlyDisconnected else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let urlSession = URLSession(configuration: .default)
        let ws = urlSession.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        self.session = urlSession
        self.task = ws
        self.handshakeState = .awaitingSessionCreated

        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(ws)
        }
    }

    /// Suspends until `session.updated` completes the GA v1 handshake, or throws on error/disconnect/timeout.
    public func waitUntilReady(timeoutSeconds: Double = 10.0) async throws {
        if handshakeState == .ready { return }
        if handshakeState == .idle {
            throw AzureTranscriptionError.notConnected
        }

        let waiterID = UUID()
        let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.failReadyWaiter(id: waiterID, error: AzureTranscriptionError.handshakeTimeout)
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if self.handshakeState == .ready {
                    cont.resume()
                } else if self.handshakeState == .idle {
                    cont.resume(throwing: AzureTranscriptionError.notConnected)
                } else {
                    self.readyWaiters[waiterID] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failReadyWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    /// Resolves Azure authentication headers (`Authorization: Bearer ...` or `api-key`) via `AuthProvider.azureHeaders()`.
    public func resolveRequestHeaders() async throws -> [String: String] {
        if let headersOverride {
            return try await headersOverride()
        }
        return try await auth.azureHeaders()
    }

    public func disconnect() {
        explicitlyDisconnected = true
        cancelIdleDormancyTimer()
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        serverVADSpeechActive = false
        teardownConnection(emitDisconnectedReason: nil)
    }

    /// Updates session configuration; sends a fresh `session.update` immediately if already ready.
    public func updateSession(_ newConfiguration: AzureTranscriptionConfiguration) async throws {
        self.configuration = newConfiguration
        self.vad = HybridVoiceActivityDetector(
            configuration: newConfiguration.vadConfiguration,
            predictor: newConfiguration.turnDetectionMode.serverVADEnabled ? nil : turnPredictor,
            speechDetector: speechDetector
        )
        serverVADSpeechActive = false
        clearCommitTrackingState()
        if handshakeState == .ready || handshakeState == .awaitingSessionUpdated {
            try await sendSessionUpdate()
        }
        if handshakeState == .ready {
            resetIdleDormancyTimer()
        }
    }

    // MARK: - Audio Streaming & Commits

    /// Streams 24 kHz mono PCM16 audio chunks.
    /// - When `.ready`: runs local VAD / streams directly.
    /// - When `.dormant`: runs local VAD with rolling `preRollBuffer`; stays dormant on silence
    ///   (zero idle reconnects/cost) and triggers a zero-clipping non-blocking reconnect on speech onset.
    /// - When handshaking: buffers frames cleanly in FIFO order (processing through VAD once during
    ///   dormant wake-up so `flushPendingActions()` never double-VADs).
    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty, !explicitlyDisconnected else { return }

        if handshakeState == .ready && !isFlushingPending {
            await processReadyAudioChunk(pcmData)
            return
        }

        if handshakeState == .dormant {
            await processDormantAudioChunk(pcmData)
            return
        }

        if shouldBufferBeforeReady() {
            if wakingFromDormant && configuration.turnDetectionMode == .clientEnergyVAD {
                processVADAndQueueRawActions(pcmData)
            } else {
                enqueuePendingAudio(pcmData)
            }
        }
    }

    /// Explicitly commits the server's input audio buffer (`{"type": "input_audio_buffer.commit"}`).
    /// Used in `.manualCommit` mode or when forcing an early commit.
    public func commitAudioBuffer() async throws {
        guard !explicitlyDisconnected else { throw AzureTranscriptionError.notConnected }

        if handshakeState == .ready && !isFlushingPending {
            let stopInfo: (Double, SpeechUtteranceMetrics?)?
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                let measuredMs = vad.trailingSilenceMs
                let metrics = vad.currentUtteranceMetrics
                vad.reset()
                stopInfo = (measuredMs, metrics)
            } else {
                stopInfo = nil
            }
            try await sendCommit(metrics: stopInfo?.1)
            if let (measuredMs, metrics) = stopInfo {
                notifySpeechStopped(endpointLatencyMs: measuredMs, metrics: metrics)
            }
            resetIdleDormancyTimer()
            return
        }

        if handshakeState == .dormant {
            var commitMetrics: SpeechUtteranceMetrics? = nil
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                let measuredMs = vad.trailingSilenceMs
                let metrics = vad.currentUtteranceMetrics
                vad.reset()
                commitMetrics = metrics
                notifySpeechStopped(endpointLatencyMs: measuredMs, metrics: metrics)
            }
            pendingActions.append(.commit(metrics: commitMetrics))
            triggerDormantReconnectIfNeeded()
            return
        }

        if shouldBufferBeforeReady() {
            pendingActions.append(.commit(metrics: nil))
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Clears any uncommitted audio on the server (`{"type": "input_audio_buffer.clear"}`) and resets local VAD.
    public func clearAudioBuffer() async throws {
        vad.reset()
        serverVADSpeechActive = false
        if handshakeState == .ready && !isFlushingPending {
            try await sendJSON(["type": "input_audio_buffer.clear"])
            resetIdleDormancyTimer()
            return
        }

        if handshakeState == .dormant {
            pendingActions.removeAll()
            return
        }

        if shouldBufferBeforeReady() {
            pendingActions.removeAll()
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Forces any active `.clientEnergyVAD` utterance to finish (committing if `minSpeechMs` and
    /// `minUtterancePeakRMS` were met, or silently clearing the buffer otherwise without emitting `.speechStopped`).
    public func flushTurnIfSpeaking() async throws {
        guard configuration.turnDetectionMode == .clientEnergyVAD else { return }
        let decision = vad.forceEndTurn()

        if handshakeState == .ready && !isFlushingPending {
            if decision.shouldCommit {
                try await sendCommit(metrics: decision.utteranceMetrics)
                notifySpeechStopped(
                    endpointLatencyMs: decision.endpointLatencyMs,
                    metrics: decision.utteranceMetrics
                )
                resetIdleDormancyTimer()
            } else if decision.shouldClearBuffer {
                logDiscardedUtterance(decision, reason: "flush_turn")
                try await sendJSON(["type": "input_audio_buffer.clear"])
                resetIdleDormancyTimer()
            }
            return
        }

        if shouldBufferBeforeReady() {
            if decision.shouldCommit {
                notifySpeechStopped(
                    endpointLatencyMs: decision.endpointLatencyMs,
                    metrics: decision.utteranceMetrics
                )
                pendingActions.append(.commit(metrics: decision.utteranceMetrics))
            } else if decision.shouldClearBuffer {
                logDiscardedUtterance(decision, reason: "flush_turn")
                pendingActions.append(.clear)
            }
            return
        }

        // Not ready and not buffering (e.g. disconnected/idle): never emit an orphan `.speechStopped`.
        if decision.shouldClearBuffer {
            logDiscardedUtterance(decision, reason: "flush_turn")
        }
    }

    // MARK: - Server Event Handling (Deterministic Injection Point)

    /// Parses and applies one raw JSON server event frame.
    /// Exposed as a public `async` method so tests can deterministically drive every protocol transition.
    public func handleServerEventJSON(_ rawJSON: String) async {
        guard let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "session.created":
            if let sessionObj = json["session"] as? [String: Any],
               let id = sessionObj["id"] as? String, !id.isEmpty {
                activeSessionID = id
            }
            if handshakeState == .idle || handshakeState == .awaitingSessionCreated {
                explicitlyDisconnected = false
                handshakeState = .awaitingSessionUpdated
                do {
                    try await sendSessionUpdate()
                } catch {
                    let message = error.localizedDescription
                    eventHandler?(.error(code: "session_update_failed", message: message))
                    failAllReadyWaiters(error: error)
                }
            }

        case "session.updated":
            if let resolvedModel = extractConfirmedModel(from: json) {
                confirmedModel = resolvedModel
            }
            if let sessionObj = json["session"] as? [String: Any],
               let id = sessionObj["id"] as? String, !id.isEmpty {
                activeSessionID = id
            }
            let wasReady = (handshakeState == .ready)
            let wasDormant = (handshakeState == .dormant)
            wakingFromDormant = false
            handshakeState = .ready
            explicitlyDisconnected = false
            if wasDormant {
                dormancyHandler?(false)
            }
            resumeAllReadyWaiters()
            if !wasReady {
                eventHandler?(.connected(model: confirmedModel))
            }
            await flushPendingActions()
            scheduleIdleDormancyTimerIfNeeded()

        case "input_audio_buffer.speech_started":
            serverVADSpeechActive = true
            cancelIdleDormancyTimer()
            eventHandler?(.speechStarted)

        case "input_audio_buffer.speech_stopped":
            serverVADSpeechActive = false
            lastEndpointLatencyMs.store(nil)
            eventHandler?(.speechStopped(endpointLatencyMs: nil, metrics: nil))
            resetIdleDormancyTimer()

        case "input_audio_buffer.committed":
            if let itemID = json["item_id"] as? String, !itemID.isEmpty {
                recordCommittedItemID(itemID)
            }

        case "input_audio_buffer.cleared":
            break

        case "conversation.item.input_audio_transcription.intermediate":
            let rawText = (json["transcript"] as? String)
                ?? (json["delta"] as? String)
                ?? (json["text"] as? String)
            if let trimmed = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                eventHandler?(.intermediateHypothesis(trimmed))
            }

        case "conversation.item.input_audio_transcription.delta":
            let deltaText = (json["delta"] as? String)
                ?? (json["transcript"] as? String)
            if let deltaText, !deltaText.isEmpty {
                eventHandler?(.delta(deltaText))
            }

        case "conversation.item.input_audio_transcription.completed":
            serverVADSpeechActive = false
            let (itemID, utteranceMetrics) = consumeCompletedItem(from: json)
            if let rawTranscript = json["transcript"] as? String {
                let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    eventHandler?(.completed(itemID: itemID, transcript: trimmed, metrics: utteranceMetrics))
                }
            }
            if handshakeState == .ready && !vad.isSpeaking {
                resetIdleDormancyTimer()
            }

        case "conversation.item.input_audio_transcription.failed":
            if let itemID = json["item_id"] as? String, !itemID.isEmpty {
                removeCommittedItemID(itemID)
                committedItemMetrics.removeValue(forKey: itemID)
            } else if !pendingCommitMetrics.isEmpty {
                pendingCommitMetrics.removeFirst()
            }
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Transcription failed")
            eventHandler?(.error(code: code, message: message))

        case "error":
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Azure transcription error")
            if Self.isSessionIdleTimeoutError(code: code, message: message) {
                enterDormantState(reason: code ?? "session_idle_timeout")
                return
            }
            if Self.isCommitError(code: code, message: message), !pendingCommitMetrics.isEmpty {
                pendingCommitMetrics.removeFirst()
            }
            eventHandler?(.error(code: code, message: message))
            if handshakeState != .ready {
                failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: code, message: message))
            }

        default:
            break
        }
    }

    /// Simulates a WebSocket receive-loop EOF/close for deterministic unit testing
    /// (such as the ~30ms follow-up close after `session_idle_timeout`, or an unexpected transient drop).
    public func simulateTransportDropForTesting(reason: String = "WebSocket closed") async {
        await handleTransportDrop(reason: reason)
    }

    /// Pure classifier for Azure Voice Live 900s idle-timeout errors that should transition into silent dormancy.
    public static func isSessionIdleTimeoutError(code: String?, message: String) -> Bool {
        if let code = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           code == "session_idle_timeout" || code == "idle_timeout" {
            return true
        }
        let lowerMsg = message.lowercased()
        return lowerMsg.contains("session_idle_timeout")
            || lowerMsg.contains("idle timeout")
            || lowerMsg.contains("inactivity timeout")
    }

    /// Pure classifier for commit-related server errors (such as `input_audio_buffer_commit_empty`)
    /// so the `pendingCommitMetrics` FIFO pops the failed commit and never shifts off-by-one.
    public static func isCommitError(code: String?, message: String) -> Bool {
        if let code = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           code.contains("commit") || code == "audio_too_short" {
            return true
        }
        let lowerMsg = message.lowercased()
        return lowerMsg.contains("commit")
            || lowerMsg.contains("buffer too small")
            || lowerMsg.contains("empty audio buffer")
    }

    // MARK: - Dormancy & Reconnect Pipeline

    private func enterDormantState(reason: String) {
        guard !explicitlyDisconnected else { return }
        telemetry.logEvent("transcription.dormant", fields: [
            "reason": reason
        ])
        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .dormant
        wakingFromDormant = false
        isFlushingPending = false
        // Keep `vad` intact so `preRollBuffer` continues rolling across dormancy!
        pendingActions.removeAll()
        clearCommitTrackingState()
        activeSessionID = nil
        if !wasDormant {
            dormancyHandler?(true)
        }
        failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: reason, message: "Session entered dormant state"))
    }

    private func cancelIdleDormancyTimer() {
        idleDormancyTask?.cancel()
        idleDormancyTask = nil
    }

    private func scheduleIdleDormancyTimerIfNeeded() {
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.idleDormancySeconds > 0,
              !vad.isSpeaking,
              !serverVADSpeechActive else {
            return
        }
        guard idleDormancyTask == nil else { return }
        let timeoutSeconds = configuration.idleDormancySeconds
        let timeoutNanos = UInt64(max(1.0, timeoutSeconds * 1_000_000_000.0))
        idleDormancyTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleLocalIdleTimeout()
        }
    }

    private func resetIdleDormancyTimer() {
        cancelIdleDormancyTimer()
        scheduleIdleDormancyTimerIfNeeded()
    }

    private func handleLocalIdleTimeout() {
        idleDormancyTask = nil
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.idleDormancySeconds > 0,
              !vad.isSpeaking,
              !serverVADSpeechActive,
              !isFlushingPending else {
            return
        }
        enterDormantState(reason: "local_idle_timeout")
    }

    private func processDormantAudioChunk(_ pcmData: Data) async {
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            let triggeredSpeech = processVADAndQueueRawActions(pcmData)
            if triggeredSpeech {
                triggerDormantReconnectIfNeeded()
            }

        case .serverVAD:
            guard let wakeChunks = vad.evaluateDormantWakeFrame(pcmData) else {
                return
            }
            for chunk in wakeChunks {
                enqueuePendingRawAudio(chunk)
            }
            triggerDormantReconnectIfNeeded()

        case .manualCommit:
            enqueuePendingRawAudio(pcmData)
            triggerDormantReconnectIfNeeded()
        }
    }

    /// Runs `vad.process(pcmData)` once and queues resulting pre-roll/speech chunks as `.rawAudio`
    /// (plus `.commit`/`.clear` if the turn ends) so `flushPendingActions()` never runs VAD twice.
    /// Returns `true` if speech activity occurred (meaning wake-up reconnect is needed).
    @discardableResult
    private func processVADAndQueueRawActions(_ pcmData: Data) -> Bool {
        let decision = vad.process(pcmData)
        if let probe = decision.smartTurnProbe {
            logSmartTurnProbe(probe)
        }
        guard decision.didStartSpeech || !decision.chunksToSend.isEmpty || decision.didEndSpeech else {
            return false
        }
        if decision.didStartSpeech {
            eventHandler?(.speechStarted)
        }
        for chunk in decision.chunksToSend {
            enqueuePendingRawAudio(chunk)
        }
        if decision.shouldCommit {
            notifySpeechStopped(
                endpointLatencyMs: decision.endpointLatencyMs,
                metrics: decision.utteranceMetrics
            )
            pendingActions.append(.commit(metrics: decision.utteranceMetrics))
        } else if decision.shouldClearBuffer {
            // Silently clear discarded short noise or far-field utterances without emitting
            // `.speechStopped`, preventing AgentSession HUD from getting stuck in "转写中…".
            logDiscardedUtterance(decision, reason: "pending_handshake")
            pendingActions.append(.clear)
        }
        return true
    }

    private func triggerDormantReconnectIfNeeded() {
        guard !explicitlyDisconnected, handshakeState == .dormant, reconnectTask == nil else {
            return
        }
        wakingFromDormant = true
        handshakeState = .awaitingSessionCreated
        dormancyHandler?(false)
        reconnectCount += 1
        telemetry.logEvent("transcription.wake_reconnect", fields: [
            "attempt": reconnectCount
        ])

        if outboundSenderOverride != nil {
            if let headersOverride {
                reconnectTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await headersOverride()
                    } catch {
                        await self.handleDormantReconnectFailure(error)
                    }
                    await self.clearReconnectTaskIfFinished()
                }
            }
            return
        }

        reconnectTask = Task { [weak self] in
            await self?.runReconnectWithBackoff(
                reason: "dormant_wake",
                immediateFirstAttempt: true,
                fallbackDisconnectReason: "Failed to reconnect transcription after dormant wake-up"
            )
        }
    }

    private func handleDormantReconnectFailure(_ error: Error) {
        guard !explicitlyDisconnected else { return }
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: error.localizedDescription)
    }

    private func clearReconnectTaskIfFinished() {
        reconnectTask = nil
    }

    private func runReconnectWithBackoff(
        reason: String,
        immediateFirstAttempt: Bool,
        fallbackDisconnectReason: String
    ) async {
        defer { reconnectTask = nil }

        let delays: [Double] = immediateFirstAttempt
            ? ([0.0] + reconnectBackoffSeconds)
            : reconnectBackoffSeconds

        var lastError: String = fallbackDisconnectReason

        for (index, delay) in delays.enumerated() {
            guard !Task.isCancelled, !explicitlyDisconnected else { return }

            if delay > 0 {
                let nanos = UInt64(max(0.0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled, !explicitlyDisconnected else { return }
            }

            if index > 0 || !immediateFirstAttempt {
                reconnectCount += 1
            }

            do {
                closeWebSocketOnly()
                try await openWebSocketConnection()
                if outboundSenderOverride != nil {
                    telemetry.logEvent("transcription.reconnected", fields: [
                        "reason": reason,
                        "attempt": index + 1
                    ])
                    return
                }
                try await waitUntilReady(timeoutSeconds: 10.0)
                telemetry.logEvent("transcription.reconnected", fields: [
                    "reason": reason,
                    "attempt": index + 1
                ])
                return
            } catch {
                lastError = error.localizedDescription
                closeWebSocketOnly()
            }
        }

        guard !Task.isCancelled, !explicitlyDisconnected else { return }
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: lastError)
    }

    private func handleReceiveLoopFailure(from ws: URLSessionWebSocketTask, reason: String) async {
        // Ignore stale EOF/close callbacks from an older socket after dormancy or reconnect.
        guard ws === self.task else { return }
        await handleTransportDrop(reason: reason)
    }

    private func handleTransportDrop(reason: String) async {
        // Suppress follow-up EOF/close errors after explicit disconnect or silent dormancy.
        guard !explicitlyDisconnected, handshakeState != .dormant else { return }
        guard reconnectTask == nil else { return }

        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        clearCommitTrackingState()
        closeWebSocketOnly()
        handshakeState = .idle
        telemetry.logEvent("transcription.transient_drop", fields: [
            "reason": reason
        ])

        reconnectTask = Task { [weak self] in
            await self?.runReconnectWithBackoff(
                reason: "transient_drop",
                immediateFirstAttempt: false,
                fallbackDisconnectReason: reason
            )
        }
    }

    private func closeWebSocketOnly() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - Private Pipeline Helpers

    private func shouldBufferBeforeReady() -> Bool {
        if isFlushingPending { return true }
        switch handshakeState {
        case .awaitingSessionCreated, .awaitingSessionUpdated:
            return true
        case .idle:
            // Allow deterministic pre-handshake buffering in test mode (when outboundSenderOverride is injected)
            // unless disconnect() was explicitly called.
            return outboundSenderOverride != nil && !explicitlyDisconnected
        case .ready, .dormant:
            return false
        }
    }

    private func enqueuePendingAudio(_ pcmData: Data) {
        pendingActions.append(.audio(pcmData))
        trimPendingAudioIfNeeded()
    }

    private func enqueuePendingRawAudio(_ pcmData: Data) {
        pendingActions.append(.rawAudio(pcmData))
        trimPendingAudioIfNeeded()
    }

    private func trimPendingAudioIfNeeded() {
        var audioCount = bufferedChunkCount()
        while audioCount > configuration.maxBufferedChunks {
            if let oldestAudioIndex = pendingActions.firstIndex(where: {
                switch $0 {
                case .audio, .rawAudio: return true
                case .commit, .clear: return false
                }
            }) {
                pendingActions.remove(at: oldestAudioIndex)
                audioCount -= 1
            } else {
                break
            }
        }
    }

    private func flushPendingActions() async {
        guard !isFlushingPending else { return }
        isFlushingPending = true
        defer { isFlushingPending = false }

        while handshakeState == .ready && !pendingActions.isEmpty {
            let next = pendingActions.removeFirst()
            switch next {
            case .audio(let chunk):
                await processReadyAudioChunk(chunk)
            case .rawAudio(let chunk):
                await sendAudioAppend(chunk)
            case .commit(let queuedMetrics):
                var metricsToSend = queuedMetrics
                var stopLatencyToEmit: Double? = nil
                if queuedMetrics == nil && configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                    stopLatencyToEmit = vad.trailingSilenceMs
                    metricsToSend = vad.currentUtteranceMetrics
                    vad.reset()
                }
                do {
                    try await sendCommit(metrics: metricsToSend)
                    if let measuredMs = stopLatencyToEmit {
                        notifySpeechStopped(endpointLatencyMs: measuredMs, metrics: metricsToSend)
                    }
                } catch {
                    // Commit failed to transmit; rollback already cleared the FIFO slot.
                }
            case .clear:
                try? await sendJSON(["type": "input_audio_buffer.clear"])
            }
        }
    }

    private func processReadyAudioChunk(_ pcmData: Data) async {
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            let decision = vad.process(pcmData)
            if let probe = decision.smartTurnProbe {
                logSmartTurnProbe(probe)
            }
            if decision.didStartSpeech || vad.isSpeaking {
                cancelIdleDormancyTimer()
            }
            if decision.didStartSpeech {
                eventHandler?(.speechStarted)
            }
            for chunk in decision.chunksToSend {
                await sendAudioAppend(chunk)
            }
            if decision.shouldCommit {
                do {
                    try await sendCommit(metrics: decision.utteranceMetrics)
                    notifySpeechStopped(
                        endpointLatencyMs: decision.endpointLatencyMs,
                        metrics: decision.utteranceMetrics
                    )
                } catch {
                    // Commit failed to transmit; FIFO slot rolled back and no orphan `.speechStopped` emitted.
                }
                resetIdleDormancyTimer()
            } else if decision.shouldClearBuffer {
                // Short noise (< minSpeechMs) or far-field speech (< minUtterancePeakRMS):
                // clear server buffer silently without emitting `.speechStopped`, because no
                // `.completed` will arrive and emitting `.speechStopped` would stall HUD status.
                logDiscardedUtterance(decision, reason: "ready")
                try? await sendJSON(["type": "input_audio_buffer.clear"])
                resetIdleDormancyTimer()
            } else if !vad.isSpeaking && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }

        case .serverVAD:
            let standbySpeech = vad.observeStandbyFrame(pcmData)
            if standbySpeech {
                resetIdleDormancyTimer()
            } else if !serverVADSpeechActive && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
            await sendAudioAppend(pcmData)

        case .manualCommit:
            if idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
            await sendAudioAppend(pcmData)
        }
    }

    /// Sends `input_audio_buffer.commit` and records `metrics` in `pendingCommitMetrics`
    /// atomically with rollback if transmission throws, keeping FIFO alignment 1:1 with server commits.
    private func sendCommit(metrics: SpeechUtteranceMetrics?) async throws {
        let token = UUID()
        pendingCommitMetrics.append(PendingCommitEntry(token: token, metrics: metrics))
        while pendingCommitMetrics.count > Self.maxTrackedCommittedItemIDs {
            pendingCommitMetrics.removeFirst()
        }
        do {
            try await sendJSON(["type": "input_audio_buffer.commit"])
        } catch {
            if let idx = pendingCommitMetrics.lastIndex(where: { $0.token == token }) {
                pendingCommitMetrics.remove(at: idx)
            }
            throw error
        }
    }

    private func notifySpeechStopped(
        endpointLatencyMs: Double?,
        metrics: SpeechUtteranceMetrics?
    ) {
        lastEndpointLatencyMs.store(endpointLatencyMs)
        if let metrics {
            logUtteranceMetrics(metrics, endpointLatencyMs: endpointLatencyMs)
        }
        eventHandler?(.speechStopped(endpointLatencyMs: endpointLatencyMs, metrics: metrics))
    }

    private func clearCommitTrackingState() {
        committedItemIDs.removeAll()
        pendingCommitMetrics.removeAll()
        committedItemMetrics.removeAll()
        lastCommittedItemID = nil
    }

    private func logUtteranceMetrics(_ metrics: SpeechUtteranceMetrics, endpointLatencyMs: Double?) {
        var fields: [String: Any] = [
            "detector": vad.speechDetector?.name ?? "energy",
            "peak_rms": (metrics.peakRMS * 10000.0).rounded() / 10000.0,
            "mean_rms": (metrics.meanRMS * 10000.0).rounded() / 10000.0,
            "duration_ms": (metrics.speechDurationMs * 10.0).rounded() / 10.0,
            "frame_count": metrics.frameCount
        ]
        if let endpointLatencyMs {
            fields["endpoint_latency_ms"] = (endpointLatencyMs * 10.0).rounded() / 10.0
        }
        telemetry.logEvent("vad.utterance_metrics", fields: fields)
    }

    private func logDiscardedUtterance(_ decision: HybridVoiceActivityDetector.Decision, reason: String) {
        if decision.rejectedAsFarField {
            logFarFieldRejected(decision, reason: reason)
        } else {
            logShortBurstDiscarded(decision, reason: reason)
        }
    }

    private func logFarFieldRejected(_ decision: HybridVoiceActivityDetector.Decision, reason: String) {
        let metrics = decision.utteranceMetrics
        var fields: [String: Any] = [
            "reason": reason,
            "detector": vad.speechDetector?.name ?? "energy",
            "min_peak_rms": (vad.configuration.minUtterancePeakRMS * 10000.0).rounded() / 10000.0
        ]
        if let metrics {
            fields["peak_rms"] = (metrics.peakRMS * 10000.0).rounded() / 10000.0
            fields["mean_rms"] = (metrics.meanRMS * 10000.0).rounded() / 10000.0
            fields["duration_ms"] = (metrics.speechDurationMs * 10.0).rounded() / 10.0
            fields["frame_count"] = metrics.frameCount
        }
        telemetry.logEvent("vad.far_field_rejected", fields: fields)
    }

    private func logShortBurstDiscarded(_ decision: HybridVoiceActivityDetector.Decision, reason: String) {
        var fields: [String: Any] = [
            "reason": reason,
            "detector": vad.speechDetector?.name ?? "energy",
            "min_speech_ms": decision.minSpeechThresholdMs ?? vad.effectiveMinSpeechMs
        ]
        if let speechMs = decision.discardedSpeechMs {
            fields["speech_ms"] = (speechMs * 10.0).rounded() / 10.0
        }
        if let prob = decision.speechProbability {
            fields["speech_prob"] = (Double(prob) * 1000.0).rounded() / 1000.0
        }
        telemetry.logEvent("vad.short_burst_discarded", fields: fields)
    }

    private func logSmartTurnProbe(_ probe: HybridVoiceActivityDetector.SmartTurnProbeResult) {
        var fields: [String: Any] = [
            "infer_ms": (probe.inferenceMs * 100.0).rounded() / 100.0,
            "trailing_silence_ms": (probe.trailingSilenceMs * 10.0).rounded() / 10.0,
            "decision": probe.decision
        ]
        if let probability = probe.probability {
            fields["prob"] = (probability * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("smart_turn.probe", fields: fields)
    }

    private func sendAudioAppend(_ pcmData: Data) async {
        guard handshakeState == .ready, !pcmData.isEmpty else { return }
        try? await sendJSON([
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString()
        ])
    }

    private func sendSessionUpdate() async throws {
        let payload = Self.makeSessionUpdatePayload(configuration: configuration)
        try await sendJSON(payload)
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let text = String(data: data, encoding: .utf8) else { return }
        if let override = outboundSenderOverride {
            try await override(text)
            return
        }
        guard let ws = task, handshakeState != .idle else {
            throw AzureTranscriptionError.notConnected
        }
        try await ws.send(.string(text))
    }

    private func runReceiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                switch message {
                case .string(let text):
                    await handleServerEventJSON(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        await handleServerEventJSON(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    let closeNote: String
                    if let reasonData = ws.closeReason,
                       let reasonText = String(data: reasonData, encoding: .utf8),
                       !reasonText.isEmpty {
                        closeNote = "\(error.localizedDescription) (\(reasonText))"
                    } else {
                        closeNote = error.localizedDescription
                    }
                    await handleReceiveLoopFailure(from: ws, reason: closeNote)
                }
                break
            }
        }
    }

    private func teardownConnection(emitDisconnectedReason reason: String?) {
        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .idle
        wakingFromDormant = false
        isFlushingPending = false
        pendingActions.removeAll()
        clearCommitTrackingState()
        lastEndpointLatencyMs.store(nil)
        activeSessionID = nil
        vad.reset()
        if wasDormant {
            dormancyHandler?(false)
        }
        failAllReadyWaiters(error: AzureTranscriptionError.notConnected)
        if let reason {
            eventHandler?(.disconnected(reason: reason))
        }
    }

    // MARK: - Correlation & Parsing Helpers

    private func recordCommittedItemID(_ itemID: String) {
        lastCommittedItemID = itemID
        committedItemIDs.append(itemID)
        if !pendingCommitMetrics.isEmpty {
            let entry = pendingCommitMetrics.removeFirst()
            committedItemMetrics[itemID] = entry.metrics
        }
        while committedItemIDs.count > Self.maxTrackedCommittedItemIDs {
            let evicted = committedItemIDs.removeFirst()
            committedItemMetrics.removeValue(forKey: evicted)
        }
    }

    private func removeCommittedItemID(_ itemID: String) {
        if let idx = committedItemIDs.firstIndex(of: itemID) {
            committedItemIDs.remove(at: idx)
        }
    }

    private func consumeCompletedItem(from json: [String: Any]) -> (itemID: String, metrics: SpeechUtteranceMetrics?) {
        let itemID: String
        if let explicitID = json["item_id"] as? String, !explicitID.isEmpty {
            removeCommittedItemID(explicitID)
            itemID = explicitID
        } else if !committedItemIDs.isEmpty {
            itemID = committedItemIDs.removeFirst()
        } else {
            itemID = lastCommittedItemID ?? ""
        }

        if !itemID.isEmpty, let bound = committedItemMetrics.removeValue(forKey: itemID) {
            return (itemID, bound)
        }
        if !pendingCommitMetrics.isEmpty {
            return (itemID, pendingCommitMetrics.removeFirst().metrics)
        }
        return (itemID, nil)
    }

    private func extractConfirmedModel(from json: [String: Any]) -> String? {
        guard let sessionObj = json["session"] as? [String: Any] else { return nil }
        if let audioObj = sessionObj["audio"] as? [String: Any],
           let inputObj = audioObj["input"] as? [String: Any],
           let transcriptionObj = inputObj["transcription"] as? [String: Any],
           let model = transcriptionObj["model"] as? String, !model.isEmpty {
            return model
        }
        if let legacyObj = sessionObj["input_audio_transcription"] as? [String: Any],
           let model = legacyObj["model"] as? String, !model.isEmpty {
            return model
        }
        return nil
    }

    private func extractErrorInfo(from json: [String: Any], fallbackMessage: String) -> (code: String?, message: String) {
        let errObj = json["error"] as? [String: Any]
        let code: String? = (errObj?["code"] as? String)
            ?? (errObj?["code"] as? Int).map(String.init)
            ?? (json["code"] as? String)
            ?? (json["code"] as? Int).map(String.init)
        let message = (errObj?["message"] as? String)
            ?? (json["message"] as? String)
            ?? fallbackMessage
        return (code, message)
    }

    private func resumeAllReadyWaiters() {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for cont in waiters.values {
            cont.resume()
        }
    }

    private func failAllReadyWaiters(error: Error) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for cont in waiters.values {
            cont.resume(throwing: error)
        }
    }

    private func failReadyWaiter(id: UUID, error: Error) {
        if let cont = readyWaiters.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    // MARK: - URL Normalization Helpers

    private static func shouldUseHostPrefixShortcut(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.contains("localhost") || lower.contains("127.0.0.1") || lower.contains("[::1]") || lower.hasPrefix("http://") || lower.hasPrefix("ws://") {
            return false
        }
        guard let host = URL(string: raw)?.host?.lowercased() else {
            return !raw.contains(".") && !raw.contains("://")
        }
        let standardSuffixes = [
            ".openai.azure.com",
            ".cognitiveservices.azure.com",
            ".services.ai.azure.com"
        ]
        for suffix in standardSuffixes where host.hasSuffix(suffix) {
            let prefix = host.dropLast(suffix.count)
            return !prefix.isEmpty && !prefix.contains(".")
        }
        return false
    }

    private static func normalizeInputToURLString(_ raw: String) -> String {
        if raw.contains("://") {
            return raw
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]") {
            return "ws://\(raw)"
        }
        if raw.contains(".") {
            return "wss://\(raw)"
        }
        // Bare Azure resource prefix such as "voice-live-tip-resource".
        let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "wss://\(cleaned).cognitiveservices.azure.com\(defaultRealtimePath)"
    }

    private static func normalizeAzureHost(_ host: String) -> String {
        let lower = host.lowercased()
        let suffixesToNormalize = [
            ".openai.azure.com",
            ".services.ai.azure.com"
        ]
        for suffix in suffixesToNormalize where lower.hasSuffix(suffix) {
            let prefixLength = host.count - suffix.count
            let prefix = String(host.prefix(prefixLength))
            if !prefix.isEmpty {
                return "\(prefix).cognitiveservices.azure.com"
            }
        }
        return host
    }
}
